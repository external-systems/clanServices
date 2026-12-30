"""What monitoring derives from its tailnet peers (specs/tailnet-services.md §9b).

    monitoring-tailnet <settings.json>

Run by tailnet-peers when a query changed. Headscale assigns the
addresses, so Nix knows none of them. On a target it writes the address
the exporters bind and the guard table's set of the servers; on the server
the files Prometheus finds its targets in. It changes nothing when nothing
changed, and a query without an answer changes nothing of its own.
"""
import ipaddress
import json
import os
import re
import subprocess
import sys

FAMILIES = (("ipv4", 4), ("ipv6", 6))


def read(path):
    try:
        with open(path) as file:
            return json.load(file)
    except FileNotFoundError:
        return None


def checked(machine):
    """The machine with both its addresses, normalised, or None."""
    for family, version in FAMILIES:
        if not machine.get(family) or ipaddress.ip_address(machine[family]).version != version:
            return None
    return {**machine, **{family: str(ipaddress.ip_address(machine[family])) for family, _ in FAMILIES}}


def write(path, text):
    """Replace a file at once; True when its content changed."""
    try:
        with open(path) as file:
            if file.read() == text:
                return False
    except FileNotFoundError:
        pass
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path + ".new", "w") as file:
        file.write(text)
    os.replace(path + ".new", path)
    return True


def targets(answer, tags):
    """Prometheus's file: a machine each, this one too when it has a tag.
    The job adds the port. A name is the machine's own choice, so one that
    is no plain name is left out and the address stands for it."""
    own = [answer["self"]] if set(tags) & set(answer["self"].get("tags") or []) else []
    found = {}
    for machine in filter(None, map(checked, own + answer["peers"])):
        name = machine.get("name") or ""
        found[machine["ipv4"]] = name if re.fullmatch(r"[A-Za-z0-9-]{1,63}", name) else machine["ipv4"]
    return json.dumps([{"targets": [address], "labels": {"instance": name}} for address, name in sorted(found.items())], indent=1) + "\n"


def nft_commands(table, machines, name="servers"):
    lines = []
    for family, version in FAMILIES:
        lines.append(f"flush set inet {table} {name}{version}")
        elements = sorted({machine[family] for machine in machines})
        if elements:
            lines.append(f"add element inet {table} {name}{version} {{ {', '.join(elements)} }}")
    return "\n".join(lines) + "\n"


def target(settings, run):
    answer = read(settings["query"])
    own = checked(answer["self"]) if answer else None
    if own is None:
        return
    # always: a reload of nftables empties the sets. This machine may be
    # the server too, and then dials itself.
    machines = [own, *filter(None, map(checked, answer["peers"]))]
    run([settings["nft"], "-f", "-"], input=nft_commands(settings["table"], machines), text=True, check=True)
    changed = write(settings["environment"], f"TAILNET_IPV4={own['ipv4']}\n")
    if settings.get("logs") and len(machines) > 1:
        # one server; the lowest address when a removed one is still listed
        host = min((machine["ipv4"] for machine in machines[1:]), key=ipaddress.ip_address)
        changed = write(settings["environment"] + ".logs", f"LOGS_HOST={host}\n") or changed
    if changed:
        run([settings["systemctl"], "--no-block", "restart", *settings["units"]], check=True)


def senders(settings, run):
    """Who may send logs: the targets. A reload of nftables empties the set."""
    answer = read(settings["query"])
    if answer is not None:
        run([settings["nft"], "-f", "-"], input=nft_commands(settings["table"], [*filter(None, map(checked, answer["peers"]))], "senders"), text=True, check=True)


def server(settings):
    for group in settings:
        answer = read(group["query"])
        if answer is not None:
            write(group["file"], targets(answer, group["tags"]))


def main(settings, run=subprocess.run):
    if "target" in settings:
        target(settings["target"], run)
    server(settings.get("server", []))
    if settings.get("senders"):
        senders(settings["senders"], run)


if __name__ == "__main__":
    with open(sys.argv[1]) as file:
        main(json.load(file))
