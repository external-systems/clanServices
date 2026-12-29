"""The devices, rules and FRR configuration of a public entry or of a node
that serves one (specs/tailnet-services.md §6).

Headscale assigns the addresses, so this runs when `tailnet-peers` has an
answer. It changes only what differs: a device that is made again cuts
every connection on it.
"""
import ipaddress
import json
import os
import subprocess
import sys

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
    keeps its device, a new one takes a free name. A reply device's MTU is
    14 more: Cilium's lookup counts the Ethernet header and drops full
    packets."""
    wanted = {settings["tunnel"]: (own6, "::", settings["mtu"])}
    if settings["role"] != "node":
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
        wanted[device.get(entry) or free.pop(0)] = (own6, entry, settings["mtu"] + 14)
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


def rules(settings):
    """(family, preference, selector, table)"""
    found = []
    for pool in settings["pools"]:
        version = f"-{ipaddress.ip_network(pool).version}"
        if settings["role"] == "node":
            found.append((version, 91, ("from", pool), settings["replyTable"]))
        elif settings["ownPods"]:
            # what comes back from a node leaves by the uplink; what the
            # entry's own pods answer goes through Cilium's end first
            found.append((version, 81, ("from", pool, "iif", settings["tunnel"]), "main"))
            found.append((version, 91, ("from", pool), settings["selfReplyTable"]))
    if settings["role"] == "entry" and settings["ownPods"]:
        for version in ("-4", "-6"):
            found.append((version, 80, ("iif", settings["selfLink"]), "main"))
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
    ip("route", "replace", "default", "via", back4, "dev", cilium, "onlink", "table", table)
    ip("-6", "route", "replace", "default", "via", back, "dev", cilium, "onlink", "table", table)


def frr_config(template, own4, entries):
    if "@ROUTER_ID@" not in template or "\n@ENTRIES@\n" not in template:
        raise ValueError("the FRR template lacks a marker")
    lines = "".join(f" neighbor {entry} peer-group ENTRIES\n" for entry in entries)
    return template.replace("@ROUTER_ID@", own4).replace("\n@ENTRIES@\n", "\n" + lines)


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


def main(settings):
    answer = read_query(settings["query"])
    if answer is None:
        print("public-entry: no answer of the tailnet yet")
        return
    own4, own6, peers = answer
    # always: a reload of nftables empties the set
    subprocess.run([settings["nft"], "-f", "-"], input=nft_commands(settings["table"], peers), text=True, check=True)

    held = held_tunnels(ip_json("-d", "link", "show", "type", "ip6tnl"), settings)
    wanted = tunnels(settings, own6, peers, held)
    for command in tunnel_commands(wanted, held):
        ip(*command)
        print(f"public-entry: ip {' '.join(command)}")
    # FRR finds a next hop in the main table; tailscaled's own table comes
    # first for everything the machine sends itself
    ip("-6", "route", "replace", settings["tailnet6"], "dev", settings["tunnel"], "metric", "1024")
    for name, (_, remote, _) in wanted.items():
        if remote != "::":
            ip("-6", "route", "replace", f"{remote}/128", "dev", name, "metric", "1024")
    if settings["role"] == "entry" and settings["ownPods"]:
        self_link(settings)
    shown = [rule for version in ("-4", "-6") for rule in held_rules(ip_json(version, "rule", "show"), version)]
    for command in rule_commands(rules(settings), shown, set(settings["preferences"])):
        ip(*command)
        print(f"public-entry: ip {' '.join(command)}")

    if settings["role"] == "node":
        with open(settings["frrTemplate"]) as file:
            config = frr_config(file.read(), own4, peers)
        if write(settings["frrConfig"], config):
            print(f"public-entry: {len(peers)} entries")
            subprocess.run([settings["systemctl"], "--no-block", "reload-or-restart", "frr.service"], check=True)


if __name__ == "__main__":
    with open(sys.argv[1]) as file:
        main(json.load(file))
