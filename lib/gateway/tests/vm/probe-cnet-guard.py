"""Probe X (2026-12-03): the guard for container networks made by hand.

Lists the subnets of every Docker and Podman network and fails when one
overlaps a range given on the command line. Prototype of the unit of
specs/host-services.md §7.2 and §7.3.
"""

import ipaddress
import json
import subprocess
import sys


def run(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False).stdout
    except (OSError, subprocess.TimeoutExpired):
        return ""


def main():
    forbidden = [ipaddress.ip_network(a) for a in sys.argv[1:]]
    found = []
    ids = run(["docker", "network", "ls", "-q"]).split()
    if ids:
        for net in json.loads(run(["docker", "network", "inspect", *ids]) or "[]"):
            for conf in (net.get("IPAM") or {}).get("Config") or []:
                if conf.get("Subnet"):
                    found.append(("docker", net["Name"], conf["Subnet"]))
    for net in json.loads(run(["podman", "network", "ls", "--format", "json"]) or "[]"):
        for sub in net.get("subnets") or []:
            found.append(("podman", net["name"], sub["subnet"]))
    bad = []
    for engine, name, subnet in found:
        parsed = ipaddress.ip_network(subnet, strict=False)
        for range_ in forbidden:
            if parsed.version == range_.version and parsed.overlaps(range_):
                bad.append(f"{engine}:{name}:{subnet} overlaps {range_}")
    print("networks=" + ",".join(f"{e}:{n}:{s}" for e, n, s in found))
    print("overlap=" + (",".join(bad) or "none"))
    return 1 if bad else 0


sys.exit(main())
