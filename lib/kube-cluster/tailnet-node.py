"""What a cluster node derives from its tailnet peers (specs/tailnet-services.md §5).

Headscale assigns the addresses, so Nix gives this program templates and
it writes the files that hold an address: the distro's drop-in, HAProxy's
configuration and the sets of the node's guard table. It changes nothing
when nothing changed, and an incomplete answer changes nothing at all.
"""
import ipaddress
import json
import os
import subprocess
import sys

FAMILIES = ("ipv4", "ipv6")


def checked(entry):
    """Both addresses of a machine, normalised; None while one is missing."""
    found = {}
    for family, version in (("ipv4", 4), ("ipv6", 6)):
        if not entry.get(family):
            return None
        address = ipaddress.ip_address(entry[family])
        if address.version != version:
            raise ValueError(f"{entry[family]} is no {family} address")
        found[family] = str(address)
    return found


def read_query(path):
    """This machine and its peers, sorted; None before the first answer."""
    try:
        with open(path) as file:
            answer = json.load(file)
    except FileNotFoundError:
        return None
    own = checked(answer["self"])
    if own is None:
        return None
    peers = [peer for peer in map(checked, answer["peers"]) if peer]
    return own, sorted(peers, key=lambda peer: int(ipaddress.ip_address(peer["ipv4"])))


def distro_config(own, is_server):
    """The distro's drop-in. `+` appends to the lists of config.yaml."""
    config = {
        "node-ip": f"{own['ipv4']},{own['ipv6']}",
        "kubelet-arg+": [f"node-ip={own['ipv4']},{own['ipv6']}"],
    }
    if is_server:
        config["tls-san+"] = [own["ipv4"], own["ipv6"]]
        metrics = f"http://127.0.0.1:2381,http://{own['ipv4']}:2381,http://[{own['ipv6']}]:2381"
        config["etcd-arg+"] = [f"listen-metrics-urls={metrics}"]
    return json.dumps(config, indent=2) + "\n"


def server_lines(own, servers, is_server, port):
    """HAProxy's servers. A server uses itself first and the others as backup."""
    lines = []
    ranked = ([(own, "")] if is_server else []) + [(server, " backup" if is_server else "") for server in servers]
    for machine, backup in ranked:
        # named by address: a peer chooses its own host name
        name = machine["ipv4"].replace(".", "-")
        lines.append(f"    server s{name}-4 {machine['ipv4']}:{port} source {own['ipv4']}{backup}")
        lines.append(f"    server s{name}-6 [{machine['ipv6']}]:{port} source [{own['ipv6']}]{backup}")
    return "\n".join(lines)


def haproxy_config(template, own, servers, is_server, ports):
    for name, port in ports.items():
        marker = f"@SERVERS_{name}@"
        if marker not in template:
            raise ValueError(f"the HAProxy template has no {marker}")
        template = template.replace(marker, server_lines(own, servers, is_server, port))
    return template


def nft_commands(table, own, classes):
    """Replace every set of the guard table in one transaction."""
    lines = []
    for name, machines in sorted(classes.items()):
        for family in FAMILIES:
            target = f"inet {table} {name}{family[-1]}"
            lines.append(f"flush set {target}")
            # the node itself is a sender too: its own fronts dial it
            elements = sorted({machine[family] for machine in [*machines, own]})
            lines.append(f"add element {target} {{ {', '.join(elements)} }}")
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
    temporary = f"{path}.new"
    with open(temporary, "w") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    os.replace(temporary, path)
    return True


def main(settings, run=subprocess.run):
    answers = {name: read_query(path) for name, path in settings["queries"].items()}
    # who reads the metrics or the logs, and people, may come later
    guests = {name: answers.pop(name, None) for name in ("scrapers", "readers", "people")}
    if None in answers.values():
        print("not every query has an answer yet", file=sys.stderr)
        return 0
    own, servers = answers["servers"]
    _, members = answers["members"]
    is_server = settings["isServer"]

    # The guard first: a new server must be let in before it is dialled.
    # Always, not on a change only: a reload of nftables empties the sets.
    classes = {"servers": servers, "members": members}
    classes |= {name: answer[1] for name, answer in guests.items() if answer}
    rules = nft_commands(settings["table"], own, classes)
    run([settings["nft"], "-f", "-"], input=rules, text=True, check=True)

    write(settings["distroConfig"], distro_config(own, is_server))

    if not is_server and not servers:
        print("no server is known yet", file=sys.stderr)
        return 0
    with open(settings["haproxyTemplate"]) as file:
        template = file.read()
    if write(settings["haproxyConfig"], haproxy_config(template, own, servers, is_server, settings["ports"])):
        # not HAProxy itself: systemd drops a reload while a unit still starts
        run([settings["systemctl"], "--no-block", "restart", settings["haproxyReload"]], check=True)
    return 0


if __name__ == "__main__":
    with open(sys.argv[1]) as file:
        sys.exit(main(json.load(file)))
