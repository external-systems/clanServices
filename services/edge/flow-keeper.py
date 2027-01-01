"""Keep long connections on their node when another node comes or goes, or
when the address moves to another entry.

FRR decides which nodes serve a public address: its routes (protocol bgp,
main table). The kernel spreads such a route again on every change, and
healthy connections move to another node and die there. The keeper gives
each address SLOTS nexthop objects in one resilient group, and routes the
address to that group in a table of its own (in main, FRR would see a better
route and withdraw its own). A connection's hash picks a slot, the slot
names a node, and the keeper replaces slots in place.

Which node a slot names comes from the nodes' tailnet addresses alone
(rendezvous hashing), so every entry makes the same table, and with one hash
seed a connection finds its node through any of them (D298). A node that
goes gives up its own slots and no other. A node that comes takes its slots
once they are idle: until then an entry may differ from the others there.

The kernel holds all state: every object carries the protocol PROTO, and a
keeper that starts takes over what it finds. Without the keeper's rules
FRR's plain routes carry the traffic.

flow-keeper <config.json> run | release
config: pools, uplinks, table, pref, idleSeconds, selfHop, tailnetLink
"""
import functools
import hashlib
import ipaddress
import itertools
import json
import os
import select
import socket
import struct
import subprocess
import sys

PROTO = 174
FIRST_ID = 0x74000000
# One message of a dump holds no group above about 450 members, and FRR
# dumps them too. Every entry of a cluster has the same number.
SLOTS = 256
# RTNLGRP_LINK, _IPV4_ROUTE, _IPV6_ROUTE, _NEXTHOP
GROUPS = (1, 7, 11, 32)
SETTLE_SECONDS = 0.01
RESYNC_SECONDS = 30
# while slots wait for their connections to end
WAITING_SECONDS = 2


def log(text):
    print(f"flow-keeper: {text}", flush=True)


def ip(*args, check=True, text=None):
    done = subprocess.run(["ip", *args], input=text, capture_output=True, text=True)
    if check and done.returncode != 0:
        raise RuntimeError(f"ip {' '.join(args)}: {done.stderr.strip()}")
    return done


def ip_json(*args):
    # a table that never held a route is an error, and means none
    done = ip("-j", *args, check=False)
    if done.returncode != 0 and "FIB table does not exist" not in done.stderr:
        raise RuntimeError(f"ip {' '.join(args)}: {done.stderr.strip()}")
    return [item for item in json.loads(done.stdout) if item] if done.stdout.strip() else []


def family(prefix):
    return f"-{ipaddress.ip_network(prefix).version}"


def host_of(route, pools):
    """The route's address as a prefix, when it is one address of a pool."""
    if route.get("dst") in (None, "default"):
        return None
    network = ipaddress.ip_network(route["dst"], strict=False)
    if network.prefixlen != network.max_prefixlen:
        return None
    if not any(network.version == pool.version and network.subnet_of(pool) for pool in pools):
        return None
    return str(network)


def hops_of(route):
    """The next hops, as (address, link)."""
    found = set()
    for hop in route.get("nexthops") or [route]:
        gateway = hop.get("gateway") or hop.get("via", {}).get("host")
        if gateway and hop.get("dev") and not {"dead", "linkdown"} & set(hop.get("flags", [])):
            found.add((gateway, hop["dev"]))
    return found


def wanted_hops(routes, pools):
    """What FRR says now: address -> its next hops."""
    wanted = {}
    for route in routes:
        host = host_of(route, pools)
        if host and hops_of(route):
            wanted.setdefault(host, set()).update(hops_of(route))
    return wanted


def identity(hop, own, self_hop):
    """What every entry calls this node: its tailnet address. An entry's own
    pods have a next hop of the machine's own."""
    return own if own and hop[0] == self_hop else hop[0]


@functools.lru_cache(maxsize=64)
def spread(nodes):
    """Slot -> node, the same wherever it is computed."""
    def weight(slot, node):
        return hashlib.sha256(f"{slot} {node}".encode()).digest()

    return [max(nodes, key=lambda node: weight(slot, node)) for slot in range(SLOTS)]


def held_groups(nexthops, routes):
    """What the kernel holds of ours: address -> (group id, [(id, hop) of
    each slot]), and address -> ids of a group that lost a slot with its link
    or is no slot group. An object that no route of ours reaches is a leftover."""
    single = {n["id"]: (n["gateway"], n["dev"]) for n in nexthops if "gateway" in n and "dev" in n}
    groups = {n["id"]: [m["id"] for m in n["group"]] for n in nexthops if "group" in n}
    held, damaged, used = {}, {}, set()
    for route in routes:
        group = route.get("nhid")
        if group not in groups:
            continue
        host = str(ipaddress.ip_network(route["dst"], strict=False))
        used |= {group, *groups[group]}
        if len(groups[group]) == SLOTS and all(m in single for m in groups[group]):
            # the kernel fills the buckets from the last member to the first
            held[host] = (group, [(m, single[m]) for m in reversed(groups[group])])
        else:
            damaged[host] = [group, *groups[group]]
    # groups first: a member that goes takes an empty group with it
    return held, damaged, [i for i in [*groups, *single] if i not in used]


def nexthop(verb, number, hop):
    return ["nexthop", verb, "id", str(number), "via", hop[0], "dev", hop[1], "onlink", "proto", str(PROTO)]


def delete(ids):
    return [["nexthop", "del", "id", str(i)] for i in ids]


def plan(wanted, held, damaged, leftovers, config, own=None, idle=None):
    """The commands from what is held to what is wanted, and how many slots
    wait until they are idle. `idle` says how long a group's slots were."""
    taken = {i for group, slots in held.values() for i in (group, *(number for number, _ in slots))}
    taken |= {i for ids in damaged.values() for i in ids} | set(leftovers)
    free = (number for number in itertools.count(FIRST_ID) if number not in taken)
    commands, waiting = delete(leftovers), 0
    for host in sorted((held.keys() | damaged.keys()) - wanted.keys()):
        ids = damaged.get(host) or [held[host][0], *(number for number, _ in held[host][1])]
        commands += [["route", "del", host, "table", str(config["table"])], *delete(ids)]
    for host in sorted(wanted):
        hops = {identity(hop, own, config["selfHop"]): hop for hop in sorted(wanted[host])}
        target = [hops[node] for node in spread(frozenset(hops))]
        if host in held:
            group, slots = held[host]
            # a node that left gives its slots away at once
            late = [i for i, (_, hop) in enumerate(slots) if hop != target[i] and hop in hops.values()]
            quiet = idle(group) if late else []
            busy = {i for i in late if quiet[i] < config["idleSeconds"]}
            waiting += len(busy)
            commands += [nexthop("replace", number, target[i]) for i, (number, hop) in enumerate(slots) if hop != target[i] and i not in busy]
            continue
        group, *numbers = itertools.islice(free, SLOTS + 1)
        commands += [nexthop("add", number, hop) for number, hop in zip(numbers, target)]
        commands.append(["group", group, numbers])
        commands.append(["route", "replace", host, "nhid", str(group), "table", str(config["table"]), "proto", str(PROTO)])
        commands += delete(damaged.get(host, []))
    return commands, waiting


def attribute(kind, data):
    return struct.pack("=HH", 4 + len(data), kind) + data + bytes(-len(data) % 4)


def group_message(group, numbers, idle_seconds):
    """RTM_NEWNEXTHOP of a resilient group: `ip` takes about 120 members."""
    members = b"".join(struct.pack("=IBBH", number, 0, 0, 0) for number in reversed(numbers))
    # times in hundredths of a second; never move a busy bucket
    table = attribute(1, struct.pack("=H", len(numbers))) + attribute(2, struct.pack("=I", idle_seconds * 100)) + attribute(3, struct.pack("=I", 0))
    body = struct.pack("=BBBBI", 0, 0, PROTO, 0, 0)
    body += attribute(1, struct.pack("=I", group)) + attribute(2, members) + attribute(3, struct.pack("=H", 1)) + attribute(12 | 0x8000, table)
    # NLM_F_REQUEST, _ACK, _EXCL, _CREATE
    return struct.pack("=IHHII", 16 + len(body), 104, 0x1 | 0x4 | 0x200 | 0x400, 1, 0) + body


def bucket_list(group):
    """Of each slot: its object and how long it was idle."""
    shown = ip_json("nexthop", "bucket", "show", "id", str(group))
    found = {item["bucket"]["index"]: (item["bucket"]["nhid"], item["bucket"]["idle_time"]) for item in shown}
    if sorted(found) != list(range(SLOTS)):
        raise RuntimeError(f"group {group} changed while it was read")
    return [found[i] for i in range(SLOTS)]


def make_group(group, numbers, idle_seconds):
    with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE) as link:
        link.bind((0, 0))
        link.settimeout(5)
        link.send(group_message(group, numbers, idle_seconds))
        error = struct.unpack_from("=i", link.recv(65536), 16)[0]
    if error:
        raise RuntimeError(f"group {group}: {os.strerror(-error)}")
    # the entries agree only while the kernel deals the buckets out like this
    if [number for number, _ in bucket_list(group)] != numbers:
        raise RuntimeError(f"group {group}: the kernel put the slots in another order")


def execute(commands, config):
    def kind(command):
        return "group" if command[0] == "group" else "del" if "del" in command else "set"

    for what, several in itertools.groupby(commands, kind):
        if what == "group":
            for _, group, numbers in several:
                make_group(group, numbers, config["idleSeconds"])
            continue
        text = "".join(" ".join(command) + "\n" for command in several)
        # what is deleted may be gone already, with its link or its last group
        ip(*(["-force"] if what == "del" else []), "-batch", "-", check=what != "del", text=text)


def rules(config):
    return [
        [family(pool), "rule", "add", "pref", str(config["pref"]), "to", pool, "iif", uplink, "lookup", str(config["table"])]
        for pool in config["pools"]
        for uplink in config["uplinks"]
    ]


def drop_rules(config):
    for version in ("-4", "-6"):
        while ip(version, "rule", "del", "pref", str(config["pref"]), check=False).returncode == 0:
            pass


def ensure_rules(config):
    """Ours are left alone when they are right: taking them away for a
    moment would move every connection."""
    wanted = {(str(ipaddress.ip_network(pool)), uplink) for pool in config["pools"] for uplink in config["uplinks"]}
    found = []
    for version in ("-4", "-6"):
        for rule in ip_json(version, "rule", "show", "pref", str(config["pref"])):
            length = rule.get("dstlen", 32 if version == "-4" else 128)
            found.append((f"{rule.get('dst')}/{length}", rule.get("iif")) if str(rule.get("table")) == str(config["table"]) else None)
    if len(found) == len(wanted) and set(found) == wanted:
        return
    drop_rules(config)
    for rule in rules(config):
        ip(*rule)
    log(f"{len(wanted)} rule(s) set")


def own_address(config):
    for link in ip_json("-6", "addr", "show", "dev", config["tailnetLink"], "scope", "global"):
        for entry in link.get("addr_info", []):
            return entry["local"]
    return None


def sync(config):
    """True when slots wait until they are idle."""
    pools = [ipaddress.ip_network(pool) for pool in config["pools"]]
    routes = [r for v in ("-4", "-6") for r in ip_json(v, "route", "show", "table", "main", "proto", "bgp")]
    mine = [r for v in ("-4", "-6") for r in ip_json(v, "route", "show", "table", str(config["table"]))]
    wanted = wanted_hops(routes, pools)
    held, damaged, leftovers = held_groups(ip_json("nexthop", "show", "proto", str(PROTO)), mine)
    commands, waiting = plan(wanted, held, damaged, leftovers, config, own_address(config), lambda group: [idle for _, idle in bucket_list(group)])
    execute(commands, config)
    for host in sorted(wanted.keys() | held.keys()):
        now, before = wanted.get(host, set()), {hop for _, hop in held.get(host, (None, []))[1]}
        if now != before:
            log(f"{host}: {len(now)} next hop(s), +{len(now - before)} -{len(before - now)}, {waiting} busy slot(s) in all")
    return waiting > 0


def listen():
    events = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
    events.bind((0, 0))
    for group in GROUPS:
        events.setsockopt(270, 1, group)  # SOL_NETLINK, NETLINK_ADD_MEMBERSHIP
    events.setblocking(False)
    return events


def drain(events):
    """Read every waiting event; lost ones do not matter, all is read again."""
    while True:
        try:
            events.recv(65536)
        except BlockingIOError:
            return
        except OSError:
            continue


def name_groups_only():
    """A route shows its group's number, not all SLOTS next hops. With them
    a route fits no message of a dump, and every reader of the routes, this
    one and FRR too, gets an empty list and no error."""
    with open("/proc/sys/net/ipv4/nexthop_compat_mode", "w") as file:
        file.write("0")


def run(config):
    name_groups_only()
    events = listen()
    failures = 0
    while True:
        drain(events)
        try:
            waiting = sync(config)
            ensure_rules(config)
            failures = 0
        except RuntimeError as error:
            # routes move while they are read: look again, but not for ever
            failures += 1
            log(f"{error} (try {failures})")
            if failures >= 5:
                raise
            select.select([], [], [], 0.1)
            continue
        if select.select([events], [], [], WAITING_SECONDS if waiting else RESYNC_SECONDS)[0]:
            select.select([], [], [], SETTLE_SECONDS)


def main():
    with open(sys.argv[1]) as file:
        config = json.load(file)
    if sys.argv[2] == "release":
        drop_rules(config)
        log("rules removed: FRR's own routes carry the traffic")
    else:
        run(config)


if __name__ == "__main__":
    main()
