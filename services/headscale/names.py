"""The names of the tailnet that stand for a machine of a list (D301).

    names.py <config.json>

MagicDNS answers with one address of a name, the first it was given, and
Headscale keeps the records in no order. So a name has the addresses of one
machine: the one it has while that one is connected, else the first of the
list that is. With none connected the last one stays.

A machine chooses its own name, so a name alone is not believed: the node
must also carry a tag the inventory gave that machine.

Headscale reads the file again when it changes.
"""
import json
import os
import subprocess
import sys
import time


def find(nodes, machine, tags):
    """The node of a machine of the inventory, or None."""
    for node in nodes:
        if node.get("name") == machine and not node.get("expired") and set(tags) & set((node.get("owner") or {}).get("tags") or []):
            return node
    return None


def choose(machines, nodes, current):
    """The addresses a name gets. `current`: those it has."""
    known = [node for node in (find(nodes, entry["name"], entry["tags"]) for entry in machines) if node and node.get("addresses")]
    connected = [node for node in known if node.get("connectedToControl")]
    for group in (connected, known):
        for node in group:
            if set(node["addresses"]) == set(current):
                return sorted(node["addresses"])
        if group:
            return sorted(group[0]["addresses"])
    return []


def records(config, nodes, old):
    found = list(config["records"])
    for name, machines in sorted(config["names"].items()):
        current = [record["value"] for record in old if record["name"] == name]
        found += [
            {"name": name, "type": "AAAA" if ":" in address else "A", "value": address}
            for address in choose(machines, nodes, current)
        ]
    return found


def read(path):
    try:
        with open(path) as file:
            return json.load(file)
    except (OSError, ValueError):
        return []


def write(path, value):
    with open(path + ".new", "w") as file:
        json.dump(value, file, indent=1)
        file.flush()
        os.fsync(file.fileno())
    os.replace(path + ".new", path)


def step(config, run=subprocess.run):
    answer = run([config["headscale"], "nodes", "list", "-o", "json"], stdout=subprocess.PIPE, timeout=30)
    if answer.returncode != 0:
        return
    old = read(config["file"])
    new = records(config, json.loads(answer.stdout) or [], old)
    if new != old:
        write(config["file"], new)
        print("records: " + ", ".join(f"{record['name']} {record['value']}" for record in new), flush=True)


def main(config):
    while True:
        try:
            step(config)
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            print(f"again in {config['interval']} s: {error}", file=sys.stderr, flush=True)
        time.sleep(config["interval"])


if __name__ == "__main__":
    with open(sys.argv[1]) as file:
        main(json.load(file))
