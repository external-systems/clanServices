"""tailnet-peers: the machines of the tailnet that carry a tag, kept in a
file, and a command run when they change (specs/tailnet-services.md §3.2).

    tailnet-peers <config.json>

The config: {"socket": path, "state": dir, "runtime": dir, "resync":
seconds, "retry": seconds, "queries": {name: {"tags": [tag], "users": [user],
"run": command or null, "required": bool, "details": bool}}}. The service is ready
when every required query is settled.

It asks this machine's tailscaled, never the network. Tags come from
Headscale, and so does the user who owns a machine without a tag; a name
is the peer's own choice, so it decides nothing. For
each query it writes <runtime>/<name>.json:

    {"self": {"ipv4": ..., "ipv6": ...},
     "peers": [{"ipv4": ..., "ipv6": ...}, ...]}

sorted by address, so equal peers are an equal file. With `details` each
machine also has its "name" in the tailnet, a label for people, and its
"tags". A machine that is
offline stays in: who is reachable is for BFD and health checks to say.

The last answer is also kept in <state>. It stands while tailscaled does
not run, and when no peer is left: an empty answer never replaces peers.
With `users` it does: a person who is gone must not stay let in.
The command gets the path of the file. It runs when the file changes and
once after a start, and again every `retry` seconds until it succeeds.
"""

import http.client
import json
import os
import socket
import subprocess
import sys
import threading
import time

# ipn.NotifyWatchOpt: the state at once, then each change of a peer, and
# never the whole network map
INITIAL_STATE, PEER_CHANGES, NO_NETMAP = 1 << 1, 1 << 12, 1 << 13
MASK = INITIAL_STATE | PEER_CHANGES | NO_NETMAP


class Local(http.client.HTTPConnection):
    """tailscaled's local API."""

    def __init__(self, path, timeout):
        super().__init__("local-tailscaled.sock", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def log(text):
    print(text, flush=True)


def addresses(node):
    found = node.get("TailscaleIPs") or []
    return {
        "ipv4": next((a for a in found if ":" not in a), None),
        "ipv6": next((a for a in found if ":" in a), None),
    }


def machine(node, details):
    found = addresses(node)
    if details:
        found["name"] = (node.get("DNSName") or "").split(".")[0] or None
        found["tags"] = sorted(node.get("Tags") or [])
    return found


def owned(peer, users, profiles):
    """Whether the peer is a device of one of these users. A machine with a
    tag belongs to nobody."""
    if peer.get("Tags"):
        return False
    return (profiles.get(str(peer.get("UserID"))) or {}).get("LoginName") in users


def answer(status, tags, details=False, users=()):
    """The file of one query, or None while tailscaled knows nothing."""
    if status.get("BackendState") != "Running" or not status.get("Self"):
        return None
    own = machine(status["Self"], details)
    if not own["ipv4"] and not own["ipv6"]:
        return None
    profiles = status.get("User") or {}
    peers = [
        machine(peer, details)
        for peer in (status.get("Peer") or {}).values()
        if set(tags) & set(peer.get("Tags") or []) or owned(peer, users, profiles)
    ]
    peers = [peer for peer in peers if peer["ipv4"] or peer["ipv6"]]
    return {"self": own, "peers": sorted(peers, key=lambda p: (p["ipv6"] or "", p["ipv4"] or ""))}


def merge(new, old, keep=True):
    """What to write: the last peers stand when none is left (`keep`)."""
    if new is None:
        return old
    if keep and old and old["peers"] and not new["peers"]:
        return {"self": new["self"], "peers": old["peers"]}
    return new


def read(path):
    try:
        with open(path) as file:
            value = json.load(file)
        return value if isinstance(value.get("peers"), list) and value.get("self") else None
    except (OSError, ValueError, AttributeError):
        return None


def write(path, value):
    with open(path + ".new", "w") as file:
        json.dump(value, file, indent=1)
        file.write("\n")
        file.flush()
        os.fsync(file.fileno())
    os.replace(path + ".new", path)


def notify(text):
    path = os.environ.get("NOTIFY_SOCKET")
    if path:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
            sock.sendto(text.encode(), "\0" + path[1:] if path[0] == "@" else path)


class Query:
    def __init__(self, name, spec, config):
        self.name, self.tags, self.run = name, spec["tags"], spec["run"]
        self.users = spec.get("users", [])
        self.file = os.path.join(config["runtime"], name + ".json")
        self.saved = os.path.join(config["state"], name + ".json")
        self.retry = config["retry"]
        self.required = spec.get("required", True)
        self.details = spec.get("details", False)
        self.value = read(self.saved)
        self.written = None
        self.due = 0.0

    def update(self, status):
        new = answer(status, self.tags, self.details, self.users) if status else None
        value = merge(new, self.value, keep=not self.users)
        if new is not None and value["peers"] != new["peers"]:
            log(f"{self.name}: no peer carries {' '.join(self.tags)}; the last {len(value['peers'])} stand")
        if value is None or value == self.written:
            return
        if value != self.value:
            write(self.saved, value)
        write(self.file, value)
        self.value = self.written = value
        self.due = time.monotonic() if self.run else 0.0
        log(f"{self.name}: {len(value['peers'])} peers")

    def act(self):
        """Run the command if it is owed; the seconds until it is again."""
        if not self.due:
            return None
        wait = self.due - time.monotonic()
        if wait > 0:
            return wait
        code = subprocess.run([self.run, self.file], check=False).returncode
        if code == 0:
            self.due = 0.0
            return None
        log(f"{self.name}: the command failed ({code}), again in {self.retry} s")
        self.due = time.monotonic() + self.retry
        return self.retry

    def settled(self):
        return self.written is not None and not self.due


def settled(queries):
    """Whether everything that others wait for is there."""
    return all(query.settled() for query in queries if query.required)


def watch(path, changed):
    """Set `changed` at every message of tailscaled, for good."""
    while True:
        try:
            api = Local(path, None)
            api.request("GET", f"/localapi/v0/watch-ipn-bus?mask={MASK}")
            reply = api.getresponse()
            while reply.status == 200 and reply.readline():
                changed.set()
        except (OSError, http.client.HTTPException):
            pass
        changed.set()
        time.sleep(1)


def ask(path):
    try:
        api = Local(path, 10)
        api.request("GET", "/localapi/v0/status")
        reply = api.getresponse()
        return json.load(reply) if reply.status == 200 else None
    except (OSError, http.client.HTTPException, ValueError):
        return None


def main():
    with open(sys.argv[1]) as file:
        config = json.load(file)
    queries = [Query(name, spec, config) for name, spec in sorted(config["queries"].items())]
    changed = threading.Event()
    threading.Thread(target=watch, args=(config["socket"], changed), daemon=True).start()
    ready = False
    while True:
        changed.clear()
        status = ask(config["socket"])
        waits = [config["resync"]]
        for query in queries:
            query.update(status)
            wait = query.act()
            if wait is not None:
                waits.append(wait)
        if not ready and settled(queries):
            ready = True
            notify("READY=1")
        if changed.wait(max(0.1, min(waits))):
            # a map comes in several messages
            time.sleep(0.2)


if __name__ == "__main__":
    main()
