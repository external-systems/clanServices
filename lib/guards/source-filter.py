"""clan-source-filter: load, fill, attach and check the tcx source
filter (lib/guards/source-filter.bpf.c, DP-S1, DP-S5).

    clan-source-filter apply <config.json>   load the program, make the
                                             deny sets equal the config,
                                             attach it FIRST on every
                                             configured link that exists
    clan-source-filter check <config.json>   exit 0 when the program is
                                             attached first, by its pinned
                                             link, on every configured
                                             link that exists
    clan-source-filter detach <link>         detach exactly this filter
                                             from a link (a test's
                                             control; the verifier puts
                                             it back)
    clan-source-filter hits                  the hit counter of each entry
                                             (a guarded destination ends
                                             with `guarded`, a link that
                                             admits only some destinations
                                             with `admit`, a link's drops
                                             of this host's own addresses
                                             as source with `own`)

The config: {"object": path, "links": [names], "deny": [cidrs],
"allow": {link: [cidrs]}, "guard": {"links": [names], "destinations":
[cidrs], "sources": [cidrs]}}. `deny` holds for every link of `links`;
`allow` names the sources that are at home on one link and pass there.
The guard holds on every link the program is on (`links` and
`guard.links`): a packet to `guard.destinations` passes only from
`guard.sources`. A link only in `guard.links` is inside: the deny sets
do not apply there. `admit` ({link: [cidrs]}, links of `links` only)
names the only destinations a link takes: any other is dropped and
counted on the link (DP-F26). `answering` ([names], links of `admit`
only): there a packet may also come FROM an admitted address, unless it
goes to an address of `deny` or to one of this host's own.

State lives in bpffs under /sys/fs/bpf/clan-source-filter: the pinned
program (`prog/clan_src_filter`) and its maps (`maps/deny4`,
`maps/deny6`, `maps/allow4`, `maps/allow6`, `maps/gdst4`, `maps/gdst6`,
`maps/gsrc4`, `maps/gsrc6`, `maps/admit4`, `maps/admit6`,
`maps/admitting`, `maps/answering`, `maps/inside`, `maps/ownsrc`) and one tcx
`bpf_link` per link
(`links/<link>`). The attachment is a pinned link, not a program
attachment: a plain detach (`bpftool net detach`, BPF_PROG_DETACH) is
refused for it, and "attached" is a stat of the pin plus the link's own
info. A new program object replaces the old one in every link at once
(BPF_LINK_UPDATE: no moment without a filter), and keeps the maps. A
link that left the config is detached. An entry that stays keeps its
counter.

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
LINKS = f"{PIN}/links"


def pinned(link):
    """The pin of a link's tcx link. bpffs refuses a name with a dot
    (EPERM), and a link name may hold one (a VLAN, `eth0.10`): a dot is
    written as `%2e`, a percent sign as `%25`."""
    return f"{LINKS}/{link.replace('%', '%25').replace('.', '%2e')}"


def unpinned(name):
    """The link name of a pin's file name."""
    return name.replace("%2e", ".").replace("%25", "%")


STATE = "/run/clan-source-filter"
NAME = "clan_src_filter"
# an apply that waits longer for the lock fails: the verifier then keeps
# the machine locked and tries again, instead of hanging
LOCK_WAIT = 30

SYS_BPF = {"x86_64": 321, "aarch64": 280}
BPF_OBJ_PIN = 6
BPF_OBJ_GET = 7
BPF_PROG_DETACH = 9
BPF_OBJ_GET_INFO_BY_FD = 15
BPF_LINK_CREATE = 28
BPF_LINK_UPDATE = 29
BPF_LINK_GET_FD_BY_ID = 30
BPF_LINK_DETACH = 34
BPF_TCX_INGRESS = 46
# tcx: with no relative program, BEFORE puts the new link first
BPF_F_BEFORE = 1 << 3


def bpftool(*args, check=True):
    done = subprocess.run(["bpftool", *args], capture_output=True, text=True, check=False)
    if check and done.returncode != 0:
        raise SystemExit(f"clan-source-filter: bpftool {' '.join(args)}: {done.stderr.strip() or done.stdout.strip()}")
    return done


def tcx_ingress():
    """(program id, link id or 0) of the tcx ingress programs of every
    link, first one first: ONE bpftool run for all links."""
    done = bpftool("-j", "net", "show", check=False)
    if done.returncode != 0:
        return {}
    found = {}

    def walk(node):
        if isinstance(node, dict):
            kind = str(node.get("kind", ""))
            if kind.startswith("tcx/ingress") and "devname" in node:
                found.setdefault(node["devname"], []).append((node.get("prog_id", node.get("id")), node.get("link_id", 0)))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(json.loads(done.stdout or "[]"))
    return found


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


class InfoByFd(ctypes.Structure):
    _fields_ = [("bpf_fd", ctypes.c_uint32), ("info_len", ctypes.c_uint32), ("info", ctypes.c_uint64)]


class LinkCreate(ctypes.Structure):
    # the tcx member of the link_create union: relative_fd, then the
    # expected revision at offset 24
    _fields_ = [
        ("prog_fd", ctypes.c_uint32),
        ("target_ifindex", ctypes.c_uint32),
        ("attach_type", ctypes.c_uint32),
        ("flags", ctypes.c_uint32),
        ("relative_fd", ctypes.c_uint32),
        ("pad", ctypes.c_uint32),
        ("expected_revision", ctypes.c_uint64),
    ]


class LinkUpdate(ctypes.Structure):
    _fields_ = [("link_fd", ctypes.c_uint32), ("new_prog_fd", ctypes.c_uint32), ("flags", ctypes.c_uint32), ("old_prog_fd", ctypes.c_uint32)]


class LinkDetach(ctypes.Structure):
    _fields_ = [("link_fd", ctypes.c_uint32)]


def obj_get(path):
    name = ctypes.create_string_buffer(path.encode())
    return bpf(BPF_OBJ_GET, ObjGet(pathname=ctypes.addressof(name)))


def obj_info(path, size):
    """The first `size` bytes of the info of a pinned object, or None."""
    try:
        fd = obj_get(path)
    except OSError:
        return None
    try:
        buffer = ctypes.create_string_buffer(size)
        bpf(BPF_OBJ_GET_INFO_BY_FD, InfoByFd(bpf_fd=fd, info_len=size, info=ctypes.addressof(buffer)))
        return buffer.raw
    except OSError:
        return None
    finally:
        os.close(fd)


def prog_id(path):
    """The id of a pinned program (bpf_prog_info: type, id), or None."""
    raw = obj_info(path, 8)
    return int.from_bytes(raw[4:8], sys.byteorder) if raw else None


def link_info(link):
    """(program id, ifindex) of a link's pinned tcx link, or None. A link
    whose device went, or that was forced off (BPF_LINK_DETACH), has
    ifindex 0 (bpf_link_info: type, id, prog_id, then tcx at 16)."""
    raw = obj_info(pinned(link), 24)
    if raw is None:
        return None
    return int.from_bytes(raw[8:12], sys.byteorder), int.from_bytes(raw[16:20], sys.byteorder)


def index_of(link):
    try:
        return socket.if_nametoindex(link)
    except OSError:
        return None


def detach_prog(path, link):
    """Detach exactly the pinned program, attached by the program API,
    from a link. `bpftool net detach` names no program, and Cilium's are
    on the same hook."""
    fd = obj_get(path)
    try:
        bpf(BPF_PROG_DETACH, ProgDetach(target_ifindex=socket.if_nametoindex(link), attach_bpf_fd=fd, attach_type=BPF_TCX_INGRESS))
    finally:
        os.close(fd)


def drop_link(link):
    """Detach a link's pinned tcx link at once (the release of a pin is
    deferred) and remove the pin."""
    pin = pinned(link)
    try:
        fd = obj_get(pin)
    except OSError:
        fd = None
    if fd is not None:
        try:
            bpf(BPF_LINK_DETACH, LinkDetach(link_fd=fd))
        except OSError:
            pass
        finally:
            os.close(fd)
    if os.path.lexists(pin):
        os.unlink(pin)


def create_link(link, index):
    """Attach the program FIRST on a link's tcx ingress by a new link,
    and pin it in place of the link's old pin."""
    os.makedirs(LINKS, exist_ok=True)
    prog = obj_get(PROG)
    try:
        fd = bpf(BPF_LINK_CREATE, LinkCreate(prog_fd=prog, target_ifindex=index, attach_type=BPF_TCX_INGRESS, flags=BPF_F_BEFORE))
    finally:
        os.close(prog)
    try:
        fresh = f"{LINKS}/new%{os.path.basename(pinned(link))}"
        if os.path.lexists(fresh):
            os.unlink(fresh)
        name = ctypes.create_string_buffer(fresh.encode())
        bpf(BPF_OBJ_PIN, ObjGet(pathname=ctypes.addressof(name), bpf_fd=fd))
        os.replace(fresh, pinned(link))
    finally:
        os.close(fd)


def update_link(link, path):
    """Swap the program of a link's pinned tcx link in one step."""
    fd = obj_get(pinned(link))
    try:
        prog = obj_get(path)
        try:
            bpf(BPF_LINK_UPDATE, LinkUpdate(link_fd=fd, new_prog_fd=prog))
        finally:
            os.close(prog)
    finally:
        os.close(fd)


def detach_link_id(ident):
    """Detach a tcx link that has no pin of ours (a pin removed while a
    process still holds the link), by its id."""
    fd = bpf(BPF_LINK_GET_FD_BY_ID, LinkDetach(link_fd=ident))
    try:
        bpf(BPF_LINK_DETACH, LinkDetach(link_fd=fd))
    finally:
        os.close(fd)


def pinned_links():
    if not os.path.isdir(LINKS):
        return []
    return [unpinned(name) for name in os.listdir(LINKS) if not name.startswith("new%")]


def detach(path, link):
    """Detach exactly this filter from a link: its pinned tcx link, or a
    program attachment of `path` made by hand."""
    if os.path.lexists(pinned(link)):
        drop_link(link)
    else:
        detach_prog(path, link)


def key_of(network):
    return network.prefixlen.to_bytes(4, sys.byteorder) + network.network_address.packed


def link_key_of(index, network):
    """An allow entry: the link's index, matched in full, then the address."""
    return (32 + network.prefixlen).to_bytes(4, sys.byteorder) + index.to_bytes(4, sys.byteorder) + network.network_address.packed


def indexes_of(config):
    """The configured links that exist, with their index: taken ONCE per
    run. A link that appears during an apply waits for the next one; it
    would get the program without its entries (an inside link was then
    filtered as an outside one, VM run 2026-12-29)."""
    names = [*all_links(config), *config.get("allow", {})]
    found = {link: index_of(link) for link in dict.fromkeys(names)}
    return {link: index for link, index in found.items() if index is not None}


def link_maps(config, indexes):
    """The keys of every map that names links by their index."""

    def entries(section, links):
        found = [(indexes[link], ipaddress.ip_network(cidr, strict=False)) for link, cidrs in config.get(section, {}).items() if link in links for cidr in cidrs]
        return [{link_key_of(index, n) for index, n in found if n.version == version} for version in (4, 6)]

    outside = {link for link in config["links"] if link in indexes}
    allow4, allow6 = entries("allow", indexes)
    admit4, admit6 = entries("admit", outside)
    return {
        "allow4": allow4,
        "allow6": allow6,
        "admit4": admit4,
        "admit6": admit6,
        "admitting": {indexes[link].to_bytes(4, sys.byteorder) for link in config.get("admit", {}) if link in outside},
        "answering": {indexes[link].to_bytes(4, sys.byteorder) for link in config.get("answering", []) if link in outside},
        "inside": {indexes[link].to_bytes(4, sys.byteorder) for link in config.get("guard", {}).get("links", []) if link in indexes and link not in outside},
    }


def host_entry(key):
    """1 when an allow key (prefix length, index, address) names one
    host: its prefix covers the index and the whole address."""
    return int(int.from_bytes(key[:4], sys.byteorder) == 32 + 8 * (len(key) - 8))


MAP_NAMES = ("deny4", "deny6", "allow4", "allow6", "gdst4", "gdst6", "gsrc4", "gsrc6", "admit4", "admit6", "admitting", "answering", "inside", "ownsrc", "own4", "own6")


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


def sync_map(path, wanted, value=None):
    """Make the map's keys equal `wanted`. A counter map's new key
    starts at 0; with `value`, every wanted key is written with
    `value(key)` (8 bytes, host order), so an entry a former loader
    wrote takes the value of now."""
    have = map_keys(path)
    for key in sorted(wanted if value else wanted - have):
        bpftool("map", "update", "pinned", path, "key", "hex", *[f"{b:02x}" for b in key], "value", "hex", *[f"{b:02x}" for b in (value(key) if value else 0).to_bytes(8, sys.byteorder)])
    for key in sorted(have - wanted):
        bpftool("map", "delete", "pinned", path, "key", "hex", *[f"{b:02x}" for b in key])
    return len(wanted - have), len(have - wanted)


def own_addresses():
    """This host's own addresses, from procfs (no program start): the
    local table's host entries (IPv4) and every IPv6 address of every
    link but the link-local ones: those are link scope, and the same
    one is at home on many links (an edge tunnel's fe80::1 and ::2)."""
    own4, own6 = set(), set()
    try:
        with open("/proc/net/fib_trie") as handle:
            lines = handle.read().splitlines()
    except OSError:
        lines = []
    for index, line in enumerate(lines[:-1]):
        words = line.split()
        if len(words) == 2 and words[0] == "|--" and "host LOCAL" in lines[index + 1]:
            own4.add(ipaddress.ip_address(words[1]).packed)
    try:
        with open("/proc/net/if_inet6") as handle:
            for line in handle:
                words = line.split()
                if len(words) >= 4 and words[3] != "20":
                    own6.add(bytes.fromhex(words[0]))
    except OSError:
        pass
    return own4, own6


def sync_own():
    """Keep own4/own6 equal to this host's addresses (R2)."""
    own4, own6 = own_addresses()
    sync_map(f"{MAPS}/own4", own4)
    sync_map(f"{MAPS}/own6", own6)


def read_state():
    try:
        with open(f"{STATE}/state.json") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return {"object": None}


def drop_pins(directory):
    """Remove a program dir's pins (the program goes with its last pin
    and its last attachment)."""
    if not os.path.isdir(directory):
        return
    for name in os.listdir(directory):
        os.unlink(f"{directory}/{name}")
    os.rmdir(directory)


def recover(state):
    """Finish what a crashed apply left behind. Returns the state to go on
    with: an unknown object, so that the replacement runs again."""
    # loaded beside the running program, never in a link: the links move
    # only after the rename
    drop_pins(f"{PIN}/next")
    if not os.path.isdir(f"{PIN}/old"):
        return state
    if prog_id(PROG) is None:
        # a crash between the two renames: the old program is still the
        # one in the links; put it back
        drop_pins(f"{PIN}/prog")
        os.rename(f"{PIN}/old", f"{PIN}/prog")
    else:
        # a crash after the renames: every link takes the program in
        # place (one step each), then the old one goes
        ours = prog_id(PROG)
        for link in pinned_links():
            info = link_info(link)
            # a link forced off its device (ifindex 0) takes no program
            if info is not None and info[0] != ours and info[1]:
                update_link(link, PROG)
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
    state = recover(read_state())
    replaced = False
    if prog_id(PROG) is None:
        # maps that outlived the program are kept with their counters
        bpftool("prog", "loadall", config["object"], f"{PIN}/prog", *map_args())
    elif state["object"] != config["object"]:
        # a new build of the program: load it beside the old one, on the
        # same maps; every link takes it below in one step
        bpftool("prog", "loadall", config["object"], f"{PIN}/next", *map_args())
        os.rename(f"{PIN}/prog", f"{PIN}/old")
        os.rename(f"{PIN}/next", f"{PIN}/prog")
        replaced = True

    sync_own()
    networks = [ipaddress.ip_network(cidr, strict=False) for cidr in config["deny"]]
    added4, removed4 = sync_map(f"{MAPS}/deny4", {key_of(n) for n in networks if n.version == 4})
    added6, removed6 = sync_map(f"{MAPS}/deny6", {key_of(n) for n in networks if n.version == 6})
    # the entries of a link follow its index of now: a link that was made
    # again has a new index, and its old entries go
    indexes = indexes_of(config)
    by_link = link_maps(config, indexes)
    # an exact host entry (value 1) passes ahead of the own-address rule
    # (the far end of an edge border's self link); a range never does
    sync_map(f"{MAPS}/allow4", by_link["allow4"], host_entry)
    sync_map(f"{MAPS}/allow6", by_link["allow6"], host_entry)
    # the destination guard
    guard = config.get("guard", {})
    guarded = [ipaddress.ip_network(cidr, strict=False) for cidr in guard.get("destinations", [])]
    sources = [ipaddress.ip_network(cidr, strict=False) for cidr in guard.get("sources", [])]
    sync_map(f"{MAPS}/gdst4", {key_of(n) for n in guarded if n.version == 4})
    sync_map(f"{MAPS}/gdst6", {key_of(n) for n in guarded if n.version == 6})
    sync_map(f"{MAPS}/gsrc4", {key_of(n) for n in sources if n.version == 4})
    sync_map(f"{MAPS}/gsrc6", {key_of(n) for n in sources if n.version == 6})
    # a link enters `admitting` only with its admitted destinations in place
    for name in ("admit4", "admit6", "answering", "admitting", "inside"):
        sync_map(f"{MAPS}/{name}", by_link[name])

    ours = prog_id(PROG)
    report = []
    if replaced:
        for link in pinned_links():
            info = link_info(link)
            # a link forced off its device (ifindex 0) takes no program
            if info is not None and info[0] != ours and info[1]:
                update_link(link, PROG)
        drop_pins(f"{PIN}/old")
    programs = tcx_ingress()
    for link in all_links(config):
        index = indexes.get(link)
        if index is None:
            report.append(f"{link}: absent")
            continue
        info = link_info(link)
        now = programs.get(link, [])
        if info is not None and info[1] == index:
            if info[0] != ours:
                update_link(link, PROG)
            if [prog for prog, _ in now[:1]] == [ours]:
                report.append(f"{link}: first")
                continue
            # something got ahead of the filter: put it first again (a
            # program is in one tcx position per link, so the old link
            # goes first)
            drop_link(link)
            report.append(f"{link}: moved to the front")
        else:
            # no pin, or its link lost the device (a link made again, or
            # one forced off). The program may still be on the link: by
            # hand, or by a link whose pin went while something held it.
            # A new link would then fail.
            for prog, ident in now:
                if prog == ours and ident:
                    try:
                        detach_link_id(ident)
                    except OSError:
                        # its last reference is gone: the kernel frees it
                        # (deferred) in a moment
                        pass
                elif prog == ours:
                    detach_prog(PROG, link)
            deadline = time.monotonic() + 2
            while any(prog == ours for prog, _ in now) and time.monotonic() < deadline:
                time.sleep(0.05)
                now = tcx_ingress().get(link, [])
            report.append(f"{link}: attached")
        create_link(link, index)
    for link in pinned_links():
        if link not in all_links(config):
            drop_link(link)
            report.append(f"{link}: detached (left the config)")
    with open(f"{STATE}/state.json.tmp", "w") as handle:
        json.dump({"object": config["object"]}, handle)
    os.replace(f"{STATE}/state.json.tmp", f"{STATE}/state.json")
    print(f"clan-source-filter: deny sets +{added4 + added6} -{removed4 + removed6} ({len(networks)} entries); {len(guarded)} guarded destinations; " + "; ".join(report))


def check(config):
    """The filter is first on every configured link that exists, by its
    own pinned link, and holds each link's entries: a stat of each pin,
    its link's info, ONE bpftool run for the order and one per map that
    names links and is not empty (DP-S5)."""
    ours = prog_id(PROG)
    if ours is None:
        print("clan-source-filter: the program is not loaded")
        return 1
    programs = None
    missing = []
    indexes = indexes_of(config)
    for link in all_links(config):
        index = indexes.get(link)
        if index is None:
            continue
        if link_info(link) != (ours, index):
            missing.append(link)
            continue
        if programs is None:
            programs = tcx_ingress()
        if [prog for prog, _ in programs.get(link, [])[:1]] != [ours]:
            missing.append(link)
    if missing:
        print(f"clan-source-filter: not first on {', '.join(missing)}")
        return 1
    for name, wanted in link_maps(config, indexes).items():
        if wanted and not wanted <= map_keys(f"{MAPS}/{name}"):
            print(f"clan-source-filter: the map {name} lacks a link's entry")
            return 1
    # the host's addresses move (DHCP, a new link): the own-address maps
    # follow at every full check; a failure here is no failed filter
    try:
        sync_own()
    except (OSError, ValueError) as error:
        print(f"clan-source-filter: own addresses not synced: {error}")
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
    for table, suffix in (("admitting", "admit"), ("ownsrc", "own")):
        done = bpftool("-j", "map", "dump", "pinned", f"{MAPS}/{table}")
        for entry in json.loads(done.stdout or "[]"):
            index = int.from_bytes(bytes(int(byte, 16) for byte in entry["key"]), sys.byteorder)
            value = entry["value"]
            count = int.from_bytes(bytes(int(byte, 16) for byte in value), sys.byteorder) if isinstance(value, list) else int(value)
            try:
                name = socket.if_indextoname(index)
            except OSError:
                name = f"ifindex {index}"
            print(f"{name} {count} {suffix}")


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "hits":
        hits()
        return 0
    if len(sys.argv) != 3 or sys.argv[1] not in ("apply", "check", "detach"):
        print(__doc__, file=sys.stderr)
        return 2
    if sys.argv[1] == "detach":
        locked(lambda: detach(PROG, sys.argv[2]))
        return 0
    with open(sys.argv[2]) as handle:
        config = json.load(handle)
    if sys.argv[1] == "check":
        return check(config)
    locked(lambda: apply(config))
    return 0


if __name__ == "__main__":
    sys.exit(main())
