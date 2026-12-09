# The router's prefix hook (specs/gateway.md G20, G22). netif writes the
# delegated prefixes to /run/netif/pd/<wan> (netif N16); a path unit runs
# this on a change. Ported from the fixture of gateway-router.
#   - The file is a set. The current prefix stays current while it is
#     listed; otherwise the first listed one is. A prefix that was
#     current and is no longer listed is retired: advertised as
#     deprecated for 2 h. An empty file: the delegation is lost (netif
#     N16 writes it on a reply without a preferred prefix and on
#     EXPIRE6), so the current prefix is retired at once and the service
#     rule goes. No file: dhcpcd has not answered since the boot. In the
#     first BOOT_WINDOW seconds of uptime the prefix on disk stays
#     current; a static timer runs the hook at 125 s, and a file still
#     absent then is believed: no delegation (specs/gateway.md G31).
#   - Its own nftables tables hold the service rewrite (G20) and the set
#     of delegated prefixes: IPv6 from a LAN zone to the WAN with another
#     source is rejected on the LAN links' ingress (`netdev router_src`),
#     so the error leaves by the link the packet came from.
#   - It converges on what is loaded, not on a file diff: each table
#     carries its generation, corerad's is recorded after the restart was
#     queued. A run that failed half way is repaired by the next.
#   - Each table loads in a transaction of its own (round G11): a LAN
#     link that is not there yet fails `router_src` (its netdev chain
#     names the links), not the service rewrite. The run then fails and
#     systemd runs it again (`Restart=on-failure`).
#   - The WAN never brings a source inside a delegated prefix
#     (`router_svc`, chain `wan`).
#   - A zone's static global IPv6 prefix is the router's own too: its
#     hosts reach the WAN with it, beside the delegated ones (G44). The
#     zone source check (`inet router`, `fib saddr . iif oif missing`)
#     already proved such a source belongs to its link.
#   - DP-K7 on a router that is a kube node (G44): the delegated /64 of
#     every zone without `fabric = true` is off limits to the node's own
#     pods: one IPv6 policy rule per pod CIDR and /64, current and
#     retired, `from <pods> to <64> prohibit` at priority RULE_PRIORITY.
#     Cilium's BPF host routing asks the FIB with the packet's source
#     (rules apply; a prohibit result is a drop), and so does the
#     kernel's forwarding. A netdev egress chain was tried first: Cilium's
#     redirect skips the netfilter egress hook (router-kube, VM run
#     2026-12-08). IfState leaves the priority alone (ownership registry).
#   - systemd drops a path event that fires while the hook runs, so the
#     hook reads the file again before it exits and repeats until it has
#     handled what is there.
# A subnet id that does not fit the delegation gets nothing.
import hashlib
import ipaddress
import json
import os
import subprocess
import sys
import time

CONFIG = json.load(open(sys.argv[1]))
PD = CONFIG["pd"]
STATE = "/var/lib/router/prefix.json"
CONF = "/run/router/corerad.toml"
APPLIED = "/run/router/corerad.applied"
ZONES = {link: (zone["subnet"], zone["dns"]) for link, zone in CONFIG["zones"].items()}
# the advertised zones without `fabric = true` (DP-K7, G44)
CLOSED = {link: zone["subnet"] for link, zone in CONFIG["zones"].items() if not zone.get("fabric", False)}
# the zones' static global IPv6 prefixes (G44)
STATIC = CONFIG.get("static", [])
# the node's own pod CIDRs (IPv6) when the router is a kube node
PODS = CONFIG.get("pods", [])
# G18: CoreRAD's metrics listener ([::1] unless monitoring moves it)
METRICS = CONFIG.get("metrics", "[::1]:9430")
SERVICE_SUBNET = CONFIG["service"]["subnet"]
STABLE = CONFIG["service"]["stable"]
LANS = CONFIG["lans"]
WAN = CONFIG["wan"]
DOMAIN = CONFIG["domain"]
PREF64 = CONFIG["pref64"]
TABLES = ["inet router_svc", "netdev router_src"]
RULE_PRIORITY = 80
RETIRED_FOR = 7200
# What a delegation may be (specs/gateway.md G30, design I20): global
# unicast, a /32 to a /64, none of the router's own static prefixes, at
# most MAX_PREFIXES. The WAN's DHCPv6 server is not trusted: `::/0` in
# the set would drop every IPv6 packet from the WAN as "spoofed".
GLOBAL = ipaddress.IPv6Network("2000::/3")
OWN = [ipaddress.IPv6Network(prefix, strict=False) for prefix in CONFIG["own"]]
MAX_PREFIXES = 8
# G31: no file in the first BOOT_WINDOW seconds of uptime is "no answer
# yet", not a lost delegation. Every run inside the window keeps the
# prefix on disk, a retry too; `router-prefix-recheck.timer` runs the
# hook once after it (OnBootSec, 125 s).
BOOT_WINDOW = 120


def subnet(prefix, number):
    """The /64 with that subnet id, or None: the delegation has no room for it."""
    network = ipaddress.ip_network(prefix)
    if network.prefixlen > 64 or number >= 2 ** (64 - network.prefixlen):
        return None
    return str(ipaddress.ip_network((int(network.network_address) + (number << 64), 64)))


def read(path):
    try:
        with open(path) as handle:
            return handle.read()
    except OSError:
        return None


def write(path, text):
    """Replace the file: whole and on disk, or not at all."""
    with open(path + ".tmp", "w") as handle:
        handle.write(text)
        handle.flush()
        os.fsync(handle.fileno())
    os.rename(path + ".tmp", path)
    directory = os.open(os.path.dirname(path), os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def load_state():
    """The state on disk. A lost, empty or damaged file is no state."""
    text = read(STATE)
    try:
        state = json.loads(text or "")
        current, retired = state["current"], state["retired"]
        if current is not None:
            current = str(ipaddress.IPv6Network(str(current) if isinstance(current, str) else ""))
        retired = {str(ipaddress.IPv6Network(prefix if isinstance(prefix, str) else "")): float(since) for prefix, since in retired.items()}
        return {"current": current, "retired": retired}
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        if text is not None:
            print(f"router-prefix: the state file is unusable ({type(error).__name__}), starting without")
        return {"current": None, "retired": {}}


def delegated(text):
    """The prefixes in netif's file that are a delegation to use, in its
    order; anything else is skipped, with a line in the journal."""
    found = []
    for word in (text or "").split():
        try:
            network = ipaddress.IPv6Network(word)
        except ValueError:
            print(f"router-prefix: {word[:64]!r} is not a delegation to use (not an IPv6 prefix with its host bits zero): skipped", flush=True)
            continue
        if not network.subnet_of(GLOBAL) or not 32 <= network.prefixlen <= 64 or any(network.overlaps(own) for own in OWN):
            print(f"router-prefix: {word} is not a delegation to use (not global unicast, not a /32 to a /64, or one of the router's own prefixes): skipped", flush=True)
            continue
        if str(network) not in found:
            found.append(str(network))
    if len(found) > MAX_PREFIXES:
        print(f"router-prefix: {len(found)} delegated prefixes, the first {MAX_PREFIXES} are used", flush=True)
    return found[:MAX_PREFIXES]


def corerad(state):
    out = ["[debug]", f'address = "{METRICS}"', "prometheus = true", ""]
    for name, (number, dns) in ZONES.items():
        out += [
            "[[interfaces]]", f'name = "{name}"', "advertise = true",
            "  [[interfaces.prefix]]", '  prefix = "::/64"',
            '  preferred_lifetime = "45m"', '  valid_lifetime = "90m"',
        ]
        for old in [subnet(prefix, number) for prefix in sorted(state["retired"])]:
            if old:
                out += [
                    "  [[interfaces.prefix]]", f'  prefix = "{old}"',
                    "  deprecated = true", '  preferred_lifetime = "1s"', '  valid_lifetime = "2h"',
                ]
        if dns:
            out += ["  [[interfaces.rdnss]]", f'  servers = ["{dns}"]']
        if DOMAIN:
            out += ["  [[interfaces.dnssl]]", f'  domain_names = ["{DOMAIN}"]']
        if PREF64:
            out += ["  [[interfaces.pref64]]", f'  prefix = "{PREF64}"']
        out += [""]
    return "\n".join(out)


def nft_set(name, elements):
    listed = f"elements = {{ {', '.join(elements)} }}" if elements else ""
    return f"  set {name} {{ type ipv6_addr; flags interval; auto-merge; {listed} }}"


def render(current, prefixes, retired):
    """The service /64 and the hook's two tables, from the delegation."""
    public = subnet(current, SERVICE_SUBNET) if current and SERVICE_SUBNET is not None else None
    rule = f"dnat ip6 prefix to ip6 daddr map {{ {public} : {STABLE} }}" if public else ""
    delegated_set = nft_set("delegated", prefixes)
    # G44: a zone's static global prefix is allowed beside the delegation
    static_set = nft_set("static", STATIC)
    exempt = ", ".join(["::", "fe80::/10"] + ([STABLE] if STABLE else []))
    bodies = {
        "inet router_svc": "\n".join([
            delegated_set,
            static_set,
            "  chain prerouting {",
            "    type nat hook prerouting priority dstnat;",
            f"    {rule}",
            "  }",
            "  chain wan {",
            "    type filter hook prerouting priority raw;",
            f'    iifname {WAN} ip6 saddr @delegated counter drop comment "WAN spoofed source"',
            "  }",
            "  chain egress {",
            "    type filter hook forward priority filter - 10;",
            f'    iifname {LANS} oifname {WAN} meta nfproto ipv6 ct direction original ip6 saddr != @delegated ip6 saddr != @static counter reject with icmpv6 policy-fail comment "egress source, forward"',
            "  }",
            # §3.5: a LAN host that calls a public service address gets
            # the reply through the router, also from its own zone or
            # from the backend itself; WAN clients keep their address
            "  chain hairpin {",
            "    type nat hook postrouting priority srcnat;",
            f'    iifname {LANS} meta nfproto ipv6 ct status dnat counter masquerade comment "service hairpin"',
            "  }",
        ]),
        "netdev router_src": "\n".join([
            delegated_set,
            static_set,
            "  chain lan {",
            f"    type filter hook ingress devices = {LANS} priority filter;",
            f'    meta protocol ip6 ip6 saddr != @delegated ip6 saddr != @static ip6 saddr != {{ {exempt} }} fib daddr oifname {WAN} counter reject with icmpv6 policy-fail comment "egress source"',
            "  }",
        ]),
    }
    return public, bodies


def closed_subnets(current, retired):
    """DP-K7 (G44): the delegated /64 of each zone without `fabric =
    true`, from the current prefix and the retired ones still valid."""
    return sorted({found for prefix in ([current] if current else []) + sorted(retired) for number in CLOSED.values() if (found := subnet(prefix, number))})


def sync_rules(closed):
    """The node's pods never reach a closed zone's delegated /64: one
    prohibit rule per pod CIDR and /64 at RULE_PRIORITY, nothing else
    there. Returns (added, removed)."""
    wanted = {(str(ipaddress.IPv6Network(pods, strict=False)), str(ipaddress.IPv6Network(target, strict=False))) for pods in PODS for target in closed}
    shown = subprocess.run(["ip", "-6", "-j", "rule", "show", "pref", str(RULE_PRIORITY)], capture_output=True, text=True, timeout=30, check=True)

    def prefix(rule, key):
        # `ip -j` prints "all" for no selector, and no length for a full one
        address = rule.get(key)
        if address in (None, "all"):
            return "::/0"
        return str(ipaddress.IPv6Network(f"{address}/{rule.get(key + 'len', 128)}", strict=False))

    have = {(prefix(rule, "src"), prefix(rule, "dst"), rule.get("action")) for rule in json.loads(shown.stdout or "[]")}
    added, removed = [], []
    for source, target, action in sorted(have):
        if action != "prohibit" or (source, target) not in wanted:
            subprocess.run(["ip", "-6", "rule", "del", "pref", str(RULE_PRIORITY), "from", source, "to", target], check=True, timeout=30)
            removed.append(target)
    present = {(source, target) for source, target, action in have if action == "prohibit"}
    for source, target in sorted(wanted - present):
        subprocess.run(["ip", "-6", "rule", "add", "pref", str(RULE_PRIORITY), "from", source, "to", target, "prohibit"], check=True, timeout=30)
        added.append(target)
    return added, removed


def handle(text):
    prefixes = delegated(text)
    state = load_state()
    now = time.time()
    uptime = time.clock_gettime(time.CLOCK_BOOTTIME)
    if text is None and state["current"] and uptime < BOOT_WINDOW:
        prefixes = [state["current"]]
        print(f"router-prefix: no answer from the WAN's DHCPv6 server yet, {uptime:.0f} s after the boot; {state['current']} stays current until the recheck", flush=True)
    current = state["current"] if state["current"] in prefixes else (prefixes[0] if prefixes else None)
    if state["current"] and state["current"] != current:
        state["retired"][state["current"]] = now
    state["current"] = current
    state["retired"] = {prefix: since for prefix, since in state["retired"].items() if prefix not in prefixes and now - since < RETIRED_FOR}
    # the intent first: a run that dies below is finished by the next
    wanted = json.dumps(state, sort_keys=True)
    if read(STATE) != wanted:
        write(STATE, wanted)

    conf = corerad(state)
    if read(CONF) != conf:
        write(CONF, conf)

    public, bodies = render(current, prefixes, state["retired"])
    replaced, failed = [], []
    for name in TABLES:
        generation = hashlib.sha256(bodies[name].encode()).hexdigest()[:16]
        loaded = subprocess.run(["nft", "list", "table", *name.split()], capture_output=True, text=True, timeout=30)
        if loaded.returncode == 0 and f'comment "generation {generation}"' in loaded.stdout:
            continue
        # one transaction per table: a table is never half there
        table = f'table {name}\ndelete table {name}\ntable {name} {{\n  comment "generation {generation}"\n{bodies[name]}\n}}\n'
        done = subprocess.run(["nft", "-f", "-"], input=table.encode(), capture_output=True, timeout=30)
        if done.returncode == 0:
            replaced.append(name)
        else:
            failed.append(name)
            print(f"router-prefix: table {name} did not load: {done.stderr.decode().strip()}", flush=True)

    # DP-K7 (G44): the rules follow the closed zones' /64s
    rules = sync_rules(closed_subnets(current, state["retired"])) if PODS and CLOSED else ([], [])

    if failed:
        # corerad waits for the run that loads every table, as before
        sys.exit(f"router-prefix: tables {failed} did not load; systemd runs the hook again")

    digest = hashlib.sha256(conf.encode()).hexdigest()
    restarted = read(APPLIED) != digest
    if restarted:
        # --no-block: corerad is ordered after this unit, so waiting for
        # its restart from inside this unit never returns
        subprocess.run(["systemctl", "--no-block", "try-restart", "corerad.service"], check=True, timeout=30)
        write(APPLIED, digest)
    print(f"router-prefix: current {current}, retired {sorted(state['retired'])}, service {public}, corerad {'restarted' if restarted else 'unchanged'}, delegated {prefixes}, table {'replaced' if replaced else 'unchanged'}{' ' + ', '.join(replaced) if replaced else ''}, pods off limits +{rules[0]} -{rules[1]}", flush=True)


if __name__ == "__main__":
    for _ in range(100):
        seen = read(PD)
        handle(seen)
        if read(PD) == seen:
            sys.exit(0)
    sys.exit("router-prefix: the prefix file keeps changing")
