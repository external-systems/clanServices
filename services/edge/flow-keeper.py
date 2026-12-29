"""Keep long connections on their node when another node comes or goes.

FRR decides which nodes serve a public address: its routes (protocol bgp,
main table). The kernel spreads such a route again on every change, and
healthy connections move to another node and die there. The keeper copies
each route's next hops into one resilient nexthop group that it edits in
place, and routes the address to that group in a table of its own (in main,
FRR would see a better route and withdraw its own).

The kernel holds all state: every object carries the protocol PROTO, and a
keeper that starts takes over what it finds. Without the keeper's rules
FRR's plain routes carry the traffic.

flow-keeper <config.json> run | release
config: pools, uplinks, table, pref, buckets, idleSeconds
"""
import ipaddress
import json
import select
import socket
import subprocess
import sys

PROTO = 174
FIRST_ID = 0x74000000
# RTNLGRP_LINK, _IPV4_ROUTE, _IPV6_ROUTE, _NEXTHOP
GROUPS = (1, 7, 11, 32)
SETTLE_SECONDS = 0.01
RESYNC_SECONDS = 30


def log(text):
    print(f"flow-keeper: {text}", flush=True)


def ip(*args, check=True):
    done = subprocess.run(["ip", *args], capture_output=True, text=True)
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


def held_groups(nexthops, routes):
    """What the kernel holds of ours: address -> (group id, {hop: id}).
    An object that no route of ours reaches is a leftover."""
    single = {n["id"]: (n["gateway"], n["dev"]) for n in nexthops if "gateway" in n and "dev" in n}
    groups = {n["id"]: [m["id"] for m in n["group"]] for n in nexthops if "group" in n}
    held, used = {}, set()
    for route in routes:
        group = route.get("nhid")
        if group not in groups:
            continue
        members = {single[m]: m for m in groups[group] if m in single}
        if len(members) != len(groups[group]):
            continue
        held[str(ipaddress.ip_network(route["dst"], strict=False))] = (group, members)
        used |= {group, *members.values()}
    # groups first: a member that goes takes an empty group with it
    ours = [*groups, *single]
    return held, [i for i in ours if i not in used]


def plan(wanted, held, leftovers, config):
    """The `ip` commands from what is held to what is wanted."""
    taken = {i for group, members in held.values() for i in (group, *members.values())} | set(leftovers)
    commands = [["nexthop", "del", "id", str(i)] for i in leftovers]

    def new_id():
        number = FIRST_ID
        while number in taken:
            number += 1
        taken.add(number)
        return number

    for host in sorted(held.keys() - wanted.keys()):
        group, members = held[host]
        commands.append([family(host), "route", "del", host, "table", str(config["table"])])
        commands += [["nexthop", "del", "id", str(i)] for i in (group, *members.values())]
    for host in sorted(wanted):
        group, members = held.get(host, (None, {}))
        added = sorted(wanted[host] - members.keys())
        gone = sorted(members.keys() - wanted[host])
        ids = dict(members)
        for hop in added:
            ids[hop] = new_id()
            commands.append(["nexthop", "add", "id", str(ids[hop]), "via", hop[0], "dev", hop[1], "onlink", "proto", str(PROTO)])
        if added:
            first = group is None
            group = new_id() if first else group
            members_now = "/".join(str(ids[hop]) for hop in sorted(ids))
            timers = ["buckets", str(config["buckets"]), "idle_timer", str(config["idleSeconds"]), "unbalanced_timer", "0"]
            commands.append(["nexthop", "add" if first else "replace", "id", str(group), "group", members_now, "type", "resilient", *timers, "proto", str(PROTO)])
            if first:
                commands.append([family(host), "route", "replace", host, "nhid", str(group), "table", str(config["table"]), "proto", str(PROTO)])
        # deleted, not left out: left out, its busy buckets would stay on it
        commands += [["nexthop", "del", "id", str(members[hop])] for hop in gone]
    return commands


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


def sync(config):
    pools = [ipaddress.ip_network(pool) for pool in config["pools"]]
    routes = [r for v in ("-4", "-6") for r in ip_json(v, "route", "show", "table", "main", "proto", "bgp")]
    own = [r for v in ("-4", "-6") for r in ip_json(v, "route", "show", "table", str(config["table"]))]
    wanted = wanted_hops(routes, pools)
    held, leftovers = held_groups(ip_json("nexthop", "show", "proto", str(PROTO)), own)
    commands = plan(wanted, held, leftovers, config)
    for command in commands:
        # a hop may be gone already, with its link or its last group
        done = ip(*command, check=False)
        if done.returncode != 0 and "del" not in command:
            raise RuntimeError(f"ip {' '.join(command)}: {done.stderr.strip()}")
    for host in sorted(wanted.keys() | held.keys()):
        now, before = wanted.get(host, set()), set(held.get(host, (None, {}))[1])
        if now != before:
            log(f"{host}: {len(now)} next hop(s), +{len(now - before)} -{len(before - now)}")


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


def run(config):
    events = listen()
    failures = 0
    while True:
        drain(events)
        try:
            sync(config)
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
        if select.select([events], [], [], RESYNC_SECONDS)[0]:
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
