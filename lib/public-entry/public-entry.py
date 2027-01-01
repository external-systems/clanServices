"""The devices, rules and FRR configuration of a public entry or of a node
that serves one, or of a machine that is both (specs/tailnet-services.md §6).

    public-entry <settings.json> [apply | status | hold | yield | stage | release | drain]

`floating-ip` says with the last four where the provider sends the public
addresses. The nodes answer by the entry with the lowest metric. `drain`
is for a shutdown: the entries send a node's pods nothing new.

Headscale assigns the addresses, so this runs when `tailnet-peers` has an
answer. It changes only what differs: a device that is made again cuts
every connection on it.
"""
import fcntl
import ipaddress
import json
import os
import subprocess
import sys
import time

METRICS = {"held": 10, "yielding": 20, "staged": 30, "unset": 50, "released": 100}
ACTIONS = {"hold": "held", "yield": "yielding", "stage": "staged", "release": "released"}
# In these states an entry's own pods answer by its own uplink, else by the
# entry that holds the addresses
OWN_UPLINK = ("held", "yielding", "unset")
# What a drain adds to a route-map: to the routes the machine sends, and to
# those of its own pods
DRAIN = {"TO-ENTRY": " set community graceful-shutdown additive", "OWN": " set local-preference 0"}
VETH_MACS = ("02:00:00:00:77:01", "02:00:00:00:77:02")


def ip(*args, check=True):
    done = subprocess.run(["ip", *args], capture_output=True, text=True)
    if check and done.returncode != 0:
        raise RuntimeError(f"ip {' '.join(args)}: {done.stderr.strip()}")
    return done.stdout


def ip_json(*args):
    # a table without a route is an error, and means none. A list by type
    # holds an empty object for every device of another type.
    out = ip("-j", *args, check=False)
    return [item for item in json.loads(out) if item] if out.strip() else []


def address(entry, family, version):
    value = ipaddress.ip_address(entry[family])
    if value.version != version:
        raise ValueError(f"{value} is no {family} address")
    return str(value)


def read_query(path):
    """This machine's two addresses and its peers' IPv6 addresses."""
    try:
        with open(path) as file:
            answer = json.load(file)
    except FileNotFoundError:
        return None
    own = answer["self"]
    if not own.get("ipv4") or not own.get("ipv6"):
        return None
    peers = sorted({address(peer, "ipv6", 6) for peer in answer["peers"] if peer.get("ipv6")})
    return address(own, "ipv4", 4), address(own, "ipv6", 6), peers


def tunnels(settings, own6, entries, held=()):
    """name -> (local, remote, mtu). The kernel gives a packet from an entry
    to the device that names it, so requests arrive there too. The names are
    fixed, for the filters that need them before a device exists: an entry
    keeps its device, a new one takes a free name."""
    wanted = {settings["tunnel"]: (own6, "::", settings["mtu"])}
    if not settings["node"]:
        return wanted
    names = settings["replyLinks"]
    if len(entries) > len(names):
        raise ValueError(f"{len(entries)} entries, and a node serves {len(names)} at most")
    device = {}
    for name in names:
        remote = dict(held).get(name, (None, None))[1]
        if remote in entries and remote not in device:
            device[remote] = name
    free = [name for name in names if name not in device.values()]
    for entry in entries:
        wanted[device.get(entry) or free.pop(0)] = (own6, entry, settings["mtu"])
    return wanted


def held_tunnels(links, settings):
    held = {}
    for link in links:
        name = link.get("ifname")
        if name in (settings["tunnel"], *settings["replyLinks"]):
            data = link.get("linkinfo", {}).get("info_data", {})
            remote = data.get("remote", "::")
            held[name] = (data.get("local"), "::" if remote == "any" else remote, link["mtu"])
    return held


def tunnel_commands(wanted, held):
    commands = [["link", "del", name] for name in sorted(held.keys() - wanted.keys())]
    for name, (local, remote, mtu) in sorted(wanted.items()):
        if held.get(name, (None, None, 0))[:2] != (local, remote):
            if name in held:
                commands.append(["link", "del", name])
            commands.append(["link", "add", name, "type", "ip6tnl", "mode", "any", "local", local, "remote", remote, "encaplimit", "none", "ttl", "64"])
            commands.append(["link", "set", name, "mtu", str(mtu), "up"])
        elif held[name][2] != mtu:
            commands.append(["link", "set", name, "mtu", str(mtu)])
    return commands


def rules(settings, links, state):
    """(family, preference, selector, table)"""
    if not settings["node"]:
        return []
    found = []
    both = settings["entry"]
    for pool in settings["pools"]:
        version = f"-{ipaddress.ip_network(pool).version}"
        if not both:
            found.append((version, 91, ("from", pool), settings["replyTable"]))
        else:
            # what comes back from a node leaves by the uplink
            found += [(version, 81, ("from", pool, "iif", link), "main") for link in sorted(links)]
            # Its own pods answer through Cilium's end of the veth pair, and
            # the kernel chooses from there: the uplink (80), or the entry
            # that holds the addresses. Not Cilium: sent from that link to
            # another, it put the pod's own address on the wire (2026-12-29).
            found.append((version, 90, ("from", pool), settings["selfReplyTable"]))
            if state not in OWN_UPLINK:
                found.append((version, 79, ("from", pool, "iif", settings["selfLink"]), settings["replyTable"]))
    if both:
        for version in ("-4", "-6"):
            found.append((version, 80, ("iif", settings["selfLink"]), "main"))
            # The answers to its own pods, before the kernel takes them for
            # its own: the address is one of this machine's
            source = settings["selfSource4"] + "/32" if version == "-4" else settings["selfSource6"] + "/128"
            found.append((version, 80, ("to", source, "iif", settings["uplink"]), settings["selfReplyTable"]))
        for pods in settings["podRanges"]:
            version = f"-{ipaddress.ip_network(pods).version}"
            found.append((version, 5280, ("to", pods), "main"))
            found.append((version, 5281, ("from", pods), settings["selfReplyTable"]))
    return found


def held_rules(shown, version):
    found = []
    for rule in shown:
        selector = []
        for side, key, length in (("from", "src", "srclen"), ("to", "dst", "dstlen")):
            if rule.get(key) not in (None, "all"):
                full = 32 if version == "-4" else 128
                selector += [side, f"{rule[key]}/{rule.get(length, full)}"]
        if rule.get("iif"):
            selector += ["iif", rule["iif"]]
        table = rule.get("table")
        found.append((version, rule["priority"], tuple(selector), table if table == "main" else int(table) if str(table).isdigit() else table))
    return found


def rule_commands(wanted, held, preferences):
    """New ones first, so an address is never without its rule."""
    def words(rule):
        version, preference, selector, table = rule
        return ["pref", str(preference), *selector, "lookup", str(table)]
    normal = [(v, p, tuple(str(ipaddress.ip_network(w)) if "/" in w else w for w in s), t) for v, p, s, t in wanted]
    ours = [rule for rule in held if rule[1] in preferences]
    return [[rule[0], "rule", "add", *words(rule)] for rule in normal if rule not in ours] + [[rule[0], "rule", "del", *words(rule)] for rule in ours if rule not in normal]


def self_link(settings):
    """The next hop of the entry's own pods: a veth pair, one end a
    Cilium device. The next hops are nobody's address, or the kernel
    refuses them as its own."""
    kernel, cilium = settings["selfLink"], settings["selfCiliumLink"]
    names = {link["ifname"] for link in ip_json("link", "show", "type", "veth")}
    if not {kernel, cilium} <= names:
        if kernel in names:
            ip("link", "del", kernel)
        ip("link", "add", kernel, "address", VETH_MACS[0], "type", "veth", "peer", "name", cilium, "address", VETH_MACS[1])
    for name in (kernel, cilium):
        ip("link", "set", name, "up")
    hop, back, back4, table = settings["selfHop"], settings["selfHopPeer"], "10.255.77.0", str(settings["selfReplyTable"])
    # the metric of the tunnel's route, or BGP sees unequal paths
    ip("-6", "route", "replace", f"{hop}/128", "dev", kernel, "metric", "1024")
    ip("-6", "neigh", "replace", hop, "lladdr", VETH_MACS[1], "dev", kernel, "nud", "permanent")
    ip("neigh", "replace", back4, "lladdr", VETH_MACS[0], "dev", cilium, "nud", "permanent")
    ip("-6", "neigh", "replace", back, "lladdr", VETH_MACS[0], "dev", cilium, "nud", "permanent")
    # Its own pods' way out: Cilium gives them the address of its end, the
    # uplink gives them its own, and the answers go back the same way
    for version, source, length in (("-4", settings["selfSource4"], 32), ("-6", settings["selfSource6"], 128)):
        ip(version, "addr", "replace", f"{source}/{length}", "dev", cilium, *(["nodad"] if version == "-6" else []))
        ip(version, "neigh", "replace", source, "lladdr", VETH_MACS[1], "dev", kernel, "nud", "permanent")
        ip(version, "route", "replace", f"{source}/{length}", "dev", kernel, "table", table)
    # a packet from this machine's own address, on a link, is no forgery here
    with open(f"/proc/sys/net/ipv4/conf/{kernel}/accept_local", "w") as file:
        file.write("1")
    ip("route", "replace", "default", "via", back4, "dev", cilium, "onlink", "table", table)
    ip("-6", "route", "replace", "default", "via", back, "dev", cilium, "onlink", "table", table)


def as_number(settings, own4):
    """An entry's own AS number: the tailnet gives no address twice."""
    return settings["entryAsnBase"] + (int(ipaddress.ip_address(own4)) & 0x3FFFFF)


def drain_lines(config):
    """[(entry of a route-map, what a drain adds)]. Not the routes of the
    other nodes: `bgp graceful-shutdown` marks those too, peer after peer,
    and for half a second an entry saw one node and gave it the connections
    of all (D298)."""
    entries = [line for line in config.splitlines() if line.startswith("route-map ")]
    return [(entry, DRAIN[entry.split()[1]]) for entry in entries if entry.split()[1] in DRAIN]


def frr_config(template, settings, own4, entries, state, drained=False):
    lines = "".join(f" neighbor {entry} peer-group ENTRIES\n" for entry in entries)
    values = {"@ROUTER_ID@": own4}
    if settings["entry"]:
        values |= {"@ASN@": str(as_number(settings, own4)), "@METRIC@": str(METRICS[state])}
    if settings["node"]:
        values["\n@ENTRIES@\n"] = "\n" + lines
    for marker, value in values.items():
        if marker not in template:
            raise ValueError(f"the FRR template lacks {marker.strip()}")
        template = template.replace(marker, value)
    if drained:
        for entry, line in drain_lines(template):
            template = template.replace(f"{entry}\n", f"{entry}\n{line}\n")
    return template


def nft_commands(table, peers):
    """Who may send tunnelled packets and speak BGP, in one transaction."""
    lines = [f"flush set inet {table} peers6"]
    if peers:
        lines.append(f"add element inet {table} peers6 {{ {', '.join(peers)} }}")
    return "\n".join(lines) + "\n"


def write(path, text):
    """Replace a file at once; True when its content changed."""
    try:
        with open(path) as file:
            if file.read() == text:
                return False
    except FileNotFoundError:
        pass
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(f"{path}.new", "w") as file:
        file.write(text)
    os.replace(f"{path}.new", path)
    return True


def held_state(settings):
    """What `floating-ip` said last. Nothing yet, or no `floating-ip` at
    all: this entry takes part and answers by its own uplink."""
    return first_line(settings["stateFile"], METRICS)


def first_line(path, known):
    try:
        with open(path) as file:
            state = file.readline().strip()
    except FileNotFoundError:
        return "unset"
    return state if state in known else "unset"


def put_state(settings, state):
    """Write the state into the file that is there: `floating-ip` is no
    root and may not make one. The close starts `public-entry-apply`."""
    if held_state(settings) == state:
        return False
    with open(settings["stateFile"], "r+" if os.path.exists(settings["stateFile"]) else "w") as file:
        file.write(state + "\n")
        file.truncate()
    return True


def wait_applied(settings, state, seconds=5):
    """Until root's half has done what the state asks for. A change that
    systemd missed is announced again."""
    end = time.monotonic() + seconds
    again = time.monotonic() + 1
    while first_line(settings["applied"], METRICS) != state:
        if time.monotonic() > end:
            return False
        if time.monotonic() > again:
            again += 1
            with open(settings["stateFile"], "r+"):
                pass
        time.sleep(0.05)
    return True


def apply(settings):
    answer = read_query(settings["query"])
    entries = read_query(settings["entryQuery"]) if settings["node"] else answer
    if answer is None or entries is None:
        print("public-entry: no answer of the tailnet yet")
        return
    own4, own6, peers = answer
    entries = entries[2]
    state = held_state(settings)
    # always: a reload of nftables empties the set
    subprocess.run([settings["nft"], "-f", "-"], input=nft_commands(settings["table"], peers), text=True, check=True)

    held = held_tunnels(ip_json("-d", "link", "show", "type", "ip6tnl"), settings)
    wanted = tunnels(settings, own6, entries, held)
    for command in tunnel_commands(wanted, held):
        ip(*command)
        print(f"public-entry: ip {' '.join(command)}")
    # FRR finds a next hop in the main table; tailscaled's own table comes
    # first for everything the machine sends itself
    ip("-6", "route", "replace", settings["tailnet6"], "dev", settings["tunnel"], "metric", "1024")
    for name, (_, remote, _) in wanted.items():
        if remote != "::":
            ip("-6", "route", "replace", f"{remote}/128", "dev", name, "metric", "1024")
    if settings["entry"] and settings["node"]:
        self_link(settings)
    shown = [rule for version in ("-4", "-6") for rule in held_rules(ip_json(version, "rule", "show"), version)]
    for command in rule_commands(rules(settings, wanted, state), shown, set(settings["preferences"])):
        ip(*command)
        print(f"public-entry: ip {' '.join(command)}")

    with open(settings["frrTemplate"]) as file:
        config = frr_config(file.read(), settings, own4, entries, state, os.path.exists(settings["drained"]))
    if write(settings["frrConfig"], config):
        print(f"public-entry: {len(peers)} peers, {len(entries)} entries, {state}")
        # not FRR itself: systemd drops a reload while a unit still starts
        subprocess.run([settings["systemctl"], "--no-block", "restart", "public-entry-frr.service"], check=True)
    write(settings["applied"], state + "\n")


def tell(settings, lines, more=()):
    """FRR looks at a changed route-map only every few seconds, `clear ... soft
    out` makes it speak now (0.2 s, up to 4 s without) and ends no session."""
    lines = ["configure terminal", *lines, "end", *(f"clear bgp {family} unicast * soft out" for family in ("ipv4", "ipv6")), *more]
    return subprocess.run([settings["vtysh"], *(word for line in lines for word in ("-c", line))], stdout=subprocess.DEVNULL, check=False).returncode == 0


def say(settings, state):
    """Tell the nodes at once; the reload that follows changes nothing."""
    tell(settings, ["route-map HOLDER permit 10", f"set metric {METRICS[state]}"])


def drain(settings):
    """Until the next boot: a reload of FRR on the way down keeps it."""
    write(settings["drained"], "")
    with open(settings["frrConfig"]) as file:
        lines = drain_lines(file.read())
    own = any(entry.startswith("route-map OWN ") for entry, _ in lines)
    again = [f"clear bgp {family} unicast ::1 soft in" for family in ("ipv4", "ipv6") if own]
    return tell(settings, [line for pair in lines for line in pair], again)


def main():
    with open(sys.argv[1]) as file:
        settings = json.load(file)
    action = sys.argv[2] if len(sys.argv) > 2 else "apply"
    if action == "status":
        print(f"{settings['name']} {held_state(settings)}")
        return
    if action not in ("apply", "drain", *ACTIONS):
        sys.exit("usage: edge-entry status|hold|yield|stage|release|drain [entry]")
    if len(sys.argv) > 3 and sys.argv[3] != settings["name"]:
        sys.exit(f"edge-entry: '{sys.argv[3]}' is not served here, '{settings['name']}' is")
    root = os.geteuid() == 0
    if root:
        os.makedirs(os.path.dirname(settings["lock"]), exist_ok=True)
    with open(settings["lock"], "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "drain":
            sys.exit(0 if drain(settings) else "edge-entry: FRR took no drain")
        if action != "apply" and put_state(settings, ACTIONS[action]):
            say(settings, ACTIONS[action])
        if root:
            apply(settings)
    if action != "apply":
        if not root and not wait_applied(settings, ACTIONS[action]):
            sys.exit("edge-entry: the state is written, and public-entry-apply.service did not follow it")
        print(f"{settings['name']} {ACTIONS[action]}")


if __name__ == "__main__":
    main()
