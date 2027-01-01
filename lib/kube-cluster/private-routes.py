"""Announce the private Services with a pod on this node (D302).

A front never hides its sender (DP-K2), so a node serves a Service for its
own pods only. An address of the private pool therefore goes to the tailnet
from the nodes with a ready pod of its Service, one route each, and
Headscale picks one of them. The API is asked every second. While it is
away nothing changes: the pods still run.
"""
import base64
import fcntl
import http.client
import ipaddress
import json
import os
import pathlib
import signal
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.parse

POOL = "clan.lol/pool=private"
NAME = "kubernetes.io/service-name"
# the configuration's own routes come and go: look again this often
PREFS_EVERY = 10
# gone after a boot: what was announced before it says nothing of the pods now
BOOTED = pathlib.Path("/run/private-routes-booted")


def inside(route, blocks):
    net = ipaddress.ip_network(route, strict=False)
    return any(net.version == block.version and net.subnet_of(block) for block in blocks)


def served(services, slices, node, blocks):
    """The addresses of the pool whose Service has a ready pod on `node`."""
    here = {
        (item["metadata"]["namespace"], item["metadata"].get("labels", {}).get(NAME))
        for item in slices
        for endpoint in item.get("endpoints") or []
        if endpoint.get("nodeName") == node and (endpoint.get("conditions") or {}).get("ready") is not False
    }
    routes = set()
    for item in services:
        meta = item["metadata"]
        if (meta["namespace"], meta["name"]) not in here or meta.get("deletionTimestamp"):
            continue
        for entry in item.get("status", {}).get("loadBalancer", {}).get("ingress") or []:
            address = ipaddress.ip_address(entry["ip"]) if entry.get("ip") else None
            if address is not None and inside(str(address), blocks):
                routes.add(f"{address}/{address.max_prefixlen}")
    return routes


def wanted(current, own, blocks):
    """Every other writer's routes stay."""
    return sorted({route for route in current if not inside(route, blocks)} | set(own))


class Api:
    """The cluster's API with the kubelet's identity."""

    def __init__(self):
        config = json.loads(subprocess.run(["kubectl", "config", "view", "--raw", "-o", "json"], check=True, capture_output=True, text=True, timeout=10).stdout)
        cluster, user = config["clusters"][0]["cluster"], config["users"][0]["user"]
        with tempfile.TemporaryDirectory() as directory:
            def file_of(source, key):
                if source.get(key):
                    return source[key]
                path = pathlib.Path(directory) / key
                path.touch(mode=0o600)
                path.write_bytes(base64.b64decode(source[f"{key}-data"]))
                return str(path)

            self.context = ssl.create_default_context(cafile=file_of(cluster, "certificate-authority"))
            self.context.load_cert_chain(file_of(user, "client-certificate"), file_of(user, "client-key"))
        self.server = urllib.parse.urlsplit(cluster["server"])
        self.connection = None

    def items(self, path, selector):
        if self.connection is None:
            self.connection = http.client.HTTPSConnection(self.server.hostname, self.server.port or 443, timeout=5, context=self.context)
        query = urllib.parse.urlencode({"labelSelector": selector, "resourceVersion": "0"})
        self.connection.request("GET", f"{path}?{query}", headers={"Accept": "application/json"})
        answer = self.connection.getresponse()
        body = answer.read()
        if answer.status != 200:
            raise OSError(f"{path}: {answer.status}")
        return json.loads(body)["items"]


def served_now(api, node, blocks):
    services = api.items("/api/v1/services", POOL)
    if not services:
        return set()
    names = sorted({item["metadata"]["name"] for item in services})
    # a request line has a limit
    selector = f"{NAME} in ({','.join(names)})" if len(names) <= 50 else NAME
    return served(services, api.items("/apis/discovery.k8s.io/v1/endpointslices", selector), node, blocks)


def announce(own, blocks, lock):
    with open(lock, "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        prefs = json.loads(subprocess.run(["tailscale", "debug", "prefs"], check=True, capture_output=True, text=True, timeout=10).stdout)
        current = prefs.get("AdvertiseRoutes") or []
        want = wanted(current, own, blocks)
        if want != sorted(current):
            subprocess.run(["tailscale", "set", f"--advertise-routes={','.join(want)}"], check=True, timeout=15)
            print(f"announced: {' '.join(sorted(own)) or 'nothing'}", flush=True)


def leave(*_):
    raise SystemExit(0)


def main(node):
    blocks = [ipaddress.ip_network(block) for block in os.environ["BLOCKS"].split(",")]
    lock = os.environ["LOCK"]
    whole = {str(block) for block in blocks} if os.environ.get("WHOLE_POOL") else set()
    signal.signal(signal.SIGTERM, leave)
    if not BOOTED.exists():
        announce(whole, blocks, lock)
        BOOTED.touch()
    api, last, looked, away = None, None, 0.0, False
    try:
        while True:
            try:
                api = api or Api()
                own = whole | served_now(api, node, blocks)
                if away:
                    print("the API answers again", flush=True)
                away = False
                if own != last or time.monotonic() - looked > PREFS_EVERY:
                    announce(own, blocks, lock)
                    last, looked = own, time.monotonic()
            except (OSError, ValueError, KeyError, http.client.HTTPException, subprocess.SubprocessError) as error:
                # the kubelet's certificate changes too: read it anew
                api = None
                if not away:
                    print(f"nothing changes: {error}", file=sys.stderr, flush=True)
                away = True
            time.sleep(1)
    finally:
        # a machine that goes down hands its addresses over first
        state = subprocess.run(["systemctl", "is-system-running"], capture_output=True, text=True).stdout.strip()
        if state == "stopping":
            announce(set(), blocks, lock)


if __name__ == "__main__":
    main(sys.argv[1])
