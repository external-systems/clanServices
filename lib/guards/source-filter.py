"""clan-source-filter: load, fill, attach and check the tcx source
filter (lib/guards/source-filter.bpf.c, DP-S1, DP-S5).

    clan-source-filter apply <config.json>   load the program, make the
                                             deny sets equal the config,
                                             attach it FIRST on every
                                             configured link that exists
    clan-source-filter check <config.json>   exit 0 when the program is
                                             attached on every configured
                                             link that exists
    clan-source-filter hits                  the hit counter of each entry
                                             (a guarded destination ends
                                             with `guarded`, a link that
                                             admits only some destinations
                                             with `admit`)

The config: {"object": path, "links": [names], "deny": [cidrs],
"allow": {link: [cidrs]}, "guard": {"links": [names], "destinations":
[cidrs], "sources": [cidrs]}}. `deny` holds for every link of `links`;
`allow` names the sources that are at home on one link and pass there.
The guard holds on every link the program is on (`links` and
`guard.links`): a packet to `guard.destinations` passes only from
`guard.sources`. A link only in `guard.links` is inside: the deny sets
do not apply there. `admit` ({link: [cidrs]}, links of `links` only)
names the only destinations a link takes: any other is dropped and
counted on the link (DP-F26).

State lives in bpffs under /sys/fs/bpf/clan-source-filter: the pinned
program (`prog/clan_src_filter`) and its maps (`maps/deny4`,
`maps/deny6`, `maps/allow4`, `maps/allow6`, `maps/gdst4`, `maps/gdst6`,
`maps/gsrc4`, `maps/gsrc6`, `maps/admit4`, `maps/admit6`,
`maps/admitting`, `maps/inside`). A new program object
replaces the old one link by link (attach the new one first, then
detach the old one), and keeps the maps. A link that left the config is
detached. An entry that stays keeps its counter.

`apply` holds a lock (`/run/clan-source-filter/lock`): the oneshot and
the verifier both run it after a deploy. It first finishes what a
crashed `apply` left in bpffs (a `next` or an `old` program dir), so a
crash cannot block every later replacement.
"""

import ctypes
import fcntl
import ipaddress
import json
import os
import platform
import socket
import subprocess
import sys
import time

PIN = "/sys/fs/bpf/clan-source-filter"
PROG = f"{PIN}/prog/clan_src_filter"
MAPS = f"{PIN}/maps"
STATE = "/run/clan-source-filter"
NAME = "clan_src_filter"
# an apply that waits longer for the lock fails: the verifier then keeps
# the machine locked and tries again, instead of hanging
LOCK_WAIT = 30

SYS_BPF = {"x86_64": 321, "aarch64": 280}
BPF_OBJ_GET = 7
BPF_PROG_DETACH = 9
BPF_TCX_INGRESS = 46


def bpftool(*args, check=True):
    done = subprocess.run(["bpftool", *args], capture_output=True, text=True, check=False)
    if check and done.returncode != 0:
        raise SystemExit(f"clan-source-filter: bpftool {' '.join(args)}: {done.stderr.strip() or done.stdout.strip()}")
    return done


def prog_id(path):
    done = bpftool("-j", "prog", "show", "pinned", path, check=False)
    if done.returncode != 0:
        return None
    return json.loads(done.stdout).get("id")


def attached(link):
    """The ids of the tcx ingress programs on a link, first one first."""
    done = bpftool("-j", "net", "show", "dev", link, check=False)
    if done.returncode != 0:
        return []
    found = []

    def walk(node):
        if isinstance(node, dict):
            kind = str(node.get("kind", ""))
            if kind.startswith("tcx/ingress") and node.get("devname", link) == link:
                found.append(node.get("prog_id", node.get("id")))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(json.loads(done.stdout))
    return found


def present(link):
    return os.path.exists(f"/sys/class/net/{link}")


def bpf(cmd, attr):
    libc = ctypes.CDLL(None, use_errno=True)
    result = libc.syscall(SYS_BPF[platform.machine()], cmd, ctypes.byref(attr), ctypes.sizeof(attr))
    if result < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return result


class ObjGet(ctypes.Structure):
    _fields_ = [("pathname", ctypes.c_uint64), ("bpf_fd", ctypes.c_uint32), ("file_flags", ctypes.c_uint32)]


class ProgDetach(ctypes.Structure):
    _fields_ = [
        ("target_ifindex", ctypes.c_uint32),
        ("attach_bpf_fd", ctypes.c_uint32),
        ("attach_type", ctypes.c_uint32),
        ("attach_flags", ctypes.c_uint32),
        ("replace_bpf_fd", ctypes.c_uint32),
        ("relative_fd", ctypes.c_uint32),
        ("expected_revision", ctypes.c_uint64),
    ]


def detach(path, link):
    """Detach exactly the pinned program from a link. `bpftool net
    detach` names no program, and Cilium's are on the same hook."""
    name = ctypes.create_string_buffer(path.encode())
    fd = bpf(BPF_OBJ_GET, ObjGet(pathname=ctypes.addressof(name)))
    try:
        bpf(BPF_PROG_DETACH, ProgDetach(target_ifindex=socket.if_nametoindex(link), attach_bpf_fd=fd, attach_type=BPF_TCX_INGRESS))
    finally:
        os.close(fd)


def attach(path, link):
    bpftool("net", "attach", "tcx_ingress", "pinned", path, "dev", link, "prepend")


def key_of(network):
    return network.prefixlen.to_bytes(4, sys.byteorder) + network.network_address.packed


def link_key_of(link, network):
    """An allow entry: the link's index, matched in full, then the address."""
    return (32 + network.prefixlen).to_bytes(4, sys.byteorder) + socket.if_nametoindex(link).to_bytes(4, sys.byteorder) + network.network_address.packed


MAP_NAMES = ("deny4", "deny6", "allow4", "allow6", "gdst4", "gdst6", "gsrc4", "gsrc6", "admit4", "admit6", "admitting", "inside")


def map_args():
    """Load on the pinned maps when every one is there (counters stay);
    else (a program with other maps ran before) start them afresh."""
    if all(os.path.exists(f"{MAPS}/{name}") for name in MAP_NAMES):
        args = []
        for name in MAP_NAMES:
            args += ["map", "name", name, "pinned", f"{MAPS}/{name}"]
        return args
    if os.path.isdir(MAPS):
        for name in os.listdir(MAPS):
            os.unlink(f"{MAPS}/{name}")
    return ["pinmaps", MAPS]


def all_links(config):
    """Every link the program is on: the outside links, then the guard's."""
    return list(dict.fromkeys(config["links"] + config.get("guard", {}).get("links", [])))


def map_keys(path):
    done = bpftool("-j", "map", "dump", "pinned", path)
    keys = set()
    for entry in json.loads(done.stdout or "[]"):
        raw = entry.get("key")
        if isinstance(raw, list):
            keys.add(bytes(int(byte, 16) for byte in raw))
    return keys


def sync_map(path, wanted):
    have = map_keys(path)
    for key in sorted(wanted - have):
        bpftool("map", "update", "pinned", path, "key", "hex", *[f"{b:02x}" for b in key], "value", "hex", *["00"] * 8)
    for key in sorted(have - wanted):
        bpftool("map", "delete", "pinned", path, "key", "hex", *[f"{b:02x}" for b in key])
    return len(wanted - have), len(have - wanted)


def read_state():
    try:
        with open(f"{STATE}/state.json") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {"object": None, "links": []}


def drop_pins(directory):
    """Remove a program dir's pins (the program goes with its last pin
    and its last attachment)."""
    if not os.path.isdir(directory):
        return
    for name in os.listdir(directory):
        os.unlink(f"{directory}/{name}")
    os.rmdir(directory)


def recover(config, state):
    """Finish what a crashed apply left behind. Returns the state to go on
    with: an unknown object, so that the replacement runs again."""
    # loaded beside the running program, never attached: the links move
    # only after the rename
    drop_pins(f"{PIN}/next")
    if not os.path.isdir(f"{PIN}/old"):
        return state
    if prog_id(PROG) is None:
        # a crash between the two renames: the old program is still the
        # attached one; put it back
        drop_pins(f"{PIN}/prog")
        os.rename(f"{PIN}/old", f"{PIN}/prog")
    else:
        # a crash after the renames: attach the program in place first,
        # then the old one goes, so no link is ever without a filter
        ours = prog_id(PROG)
        old = prog_id(f"{PIN}/old/{NAME}")
        for link in set(all_links(config)) | set(state["links"]):
            if not present(link):
                continue
            if link in all_links(config) and ours not in attached(link):
                attach(PROG, link)
            if old is not None and old in attached(link):
                detach(f"{PIN}/old/{NAME}", link)
        drop_pins(f"{PIN}/old")
    return {**state, "object": None}


def locked(work):
    """Run `work` under the apply lock."""
    os.makedirs(STATE, exist_ok=True)
    with open(f"{STATE}/lock", "w") as handle:
        deadline = time.monotonic() + LOCK_WAIT
        while True:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    raise SystemExit(f"clan-source-filter: another apply holds {STATE}/lock for over {LOCK_WAIT} s")
                time.sleep(0.1)
        return work()


def apply(config):
    os.makedirs(PIN, exist_ok=True)
    state = recover(config, read_state())
    replaced = None
    if prog_id(PROG) is None:
        # maps that outlived the program are kept with their counters
        bpftool("prog", "loadall", config["object"], f"{PIN}/prog", *map_args())
    elif state["object"] != config["object"]:
        # a new build of the program: load it beside the old one, on the
        # same maps; the links below move to it one by one
        bpftool("prog", "loadall", config["object"], f"{PIN}/next", *map_args())
        os.rename(f"{PIN}/prog", f"{PIN}/old")
        os.rename(f"{PIN}/next", f"{PIN}/prog")
        replaced = f"{PIN}/old/{NAME}"

    networks = [ipaddress.ip_network(cidr, strict=False) for cidr in config["deny"]]
    added4, removed4 = sync_map(f"{MAPS}/deny4", {key_of(n) for n in networks if n.version == 4})
    added6, removed6 = sync_map(f"{MAPS}/deny6", {key_of(n) for n in networks if n.version == 6})
    # the allow sets follow the links' indexes of now: a link that was
    # made again has a new index, and its old entries go
    own = [(link, ipaddress.ip_network(cidr, strict=False)) for link, cidrs in config.get("allow", {}).items() if present(link) for cidr in cidrs]
    sync_map(f"{MAPS}/allow4", {link_key_of(link, n) for link, n in own if n.version == 4})
    sync_map(f"{MAPS}/allow6", {link_key_of(link, n) for link, n in own if n.version == 6})
    # the destination guard, and the inside links by their index of now
    guard = config.get("guard", {})
    guarded = [ipaddress.ip_network(cidr, strict=False) for cidr in guard.get("destinations", [])]
    sources = [ipaddress.ip_network(cidr, strict=False) for cidr in guard.get("sources", [])]
    sync_map(f"{MAPS}/gdst4", {key_of(n) for n in guarded if n.version == 4})
    sync_map(f"{MAPS}/gdst6", {key_of(n) for n in guarded if n.version == 6})
    sync_map(f"{MAPS}/gsrc4", {key_of(n) for n in sources if n.version == 4})
    sync_map(f"{MAPS}/gsrc6", {key_of(n) for n in sources if n.version == 6})
    # the admitted destinations, by the links' indexes of now; a link
    # enters `admitting` only with its entries in place
    admitted = [(link, ipaddress.ip_network(cidr, strict=False)) for link, cidrs in config.get("admit", {}).items() if link in config["links"] and present(link) for cidr in cidrs]
    sync_map(f"{MAPS}/admit4", {link_key_of(link, n) for link, n in admitted if n.version == 4})
    sync_map(f"{MAPS}/admit6", {link_key_of(link, n) for link, n in admitted if n.version == 6})
    sync_map(f"{MAPS}/admitting", {socket.if_nametoindex(link).to_bytes(4, sys.byteorder) for link in config.get("admit", {}) if link in config["links"] and present(link)})
    sync_map(f"{MAPS}/inside", {socket.if_nametoindex(link).to_bytes(4, sys.byteorder) for link in guard.get("links", []) if link not in config["links"] and present(link)})

    ours = prog_id(PROG)
    old = prog_id(replaced) if replaced else None
    report = []
    for link in all_links(config):
        if not present(link):
            report.append(f"{link}: absent")
            continue
        now = attached(link)
        if ours not in now:
            attach(PROG, link)
            report.append(f"{link}: attached")
        elif now[0] != ours:
            # something got ahead of the filter: put it first again
            detach(PROG, link)
            attach(PROG, link)
            report.append(f"{link}: moved to the front")
        else:
            report.append(f"{link}: first")
        if old is not None and old in attached(link):
            detach(replaced, link)
    for link in state["links"]:
        if link not in all_links(config) and present(link) and ours in attached(link):
            detach(PROG, link)
            report.append(f"{link}: detached (left the config)")
    if replaced:
        for link in state["links"]:
            if present(link) and old in attached(link):
                detach(replaced, link)
        drop_pins(f"{PIN}/old")
    with open(f"{STATE}/state.json.tmp", "w") as handle:
        json.dump({"object": config["object"], "links": all_links(config)}, handle)
    os.replace(f"{STATE}/state.json.tmp", f"{STATE}/state.json")
    print(f"clan-source-filter: deny sets +{added4 + added6} -{removed4 + removed6} ({len(networks)} entries); {len(guarded)} guarded destinations; " + "; ".join(report))


def check(config):
    ours = prog_id(PROG)
    if ours is None:
        print("clan-source-filter: the program is not loaded")
        return 1
    missing = [link for link in all_links(config) if present(link) and (attached(link) or [None])[0] != ours]
    if missing:
        print(f"clan-source-filter: not first on {', '.join(missing)}")
        return 1
    return 0


def hits():
    for family, size in (("deny4", 4), ("deny6", 16), ("gdst4", 4), ("gdst6", 16)):
        done = bpftool("-j", "map", "dump", "pinned", f"{MAPS}/{family}")
        for entry in json.loads(done.stdout or "[]"):
            raw = bytes(int(byte, 16) for byte in entry["key"])
            value = entry["value"]
            count = int.from_bytes(bytes(int(byte, 16) for byte in value), sys.byteorder) if isinstance(value, list) else int(value)
            address = ipaddress.ip_address(raw[4:4 + size])
            suffix = " guarded" if family.startswith("gdst") else ""
            print(f"{address}/{int.from_bytes(raw[:4], sys.byteorder)} {count}{suffix}")
    done = bpftool("-j", "map", "dump", "pinned", f"{MAPS}/admitting")
    for entry in json.loads(done.stdout or "[]"):
        index = int.from_bytes(bytes(int(byte, 16) for byte in entry["key"]), sys.byteorder)
        value = entry["value"]
        count = int.from_bytes(bytes(int(byte, 16) for byte in value), sys.byteorder) if isinstance(value, list) else int(value)
        try:
            name = socket.if_indextoname(index)
        except OSError:
            name = f"ifindex {index}"
        print(f"{name} {count} admit")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "hits":
        hits()
        return 0
    if len(sys.argv) != 3 or sys.argv[1] not in ("apply", "check"):
        print(__doc__, file=sys.stderr)
        return 2
    with open(sys.argv[2]) as handle:
        config = json.load(handle)
    if sys.argv[1] == "check":
        return check(config)
    locked(lambda: apply(config))
    return 0


if __name__ == "__main__":
    sys.exit(main())
