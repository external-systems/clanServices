# The prefix hook's tables (specs/gateway.md G22, G44), rendered by the
# real script from a sample configuration. Pure Python in the build
# sandbox: nothing is loaded, no VM. `checks.router-prefix`.
#
#   python3 router-prefix-check.py <router-prefix.py>
import importlib.util
import json
import os
import sys
import tempfile

CONFIG = {
    "pd": "/nonexistent/pd",
    "zones": {
        # a zone without `fabric = true`, one with it
        "eth2": {"subnet": 1, "dns": "fd00:10:1::1", "fabric": False},
        "eth3": {"subnet": 2, "dns": None, "fabric": True},
    },
    "service": {"subnet": 15, "stable": "fd00:10:5::/64"},
    "lans": '{ "eth2", "eth3", "eth4" }',
    "wan": '"eth1"',
    "domain": None,
    "pref64": None,
    "own": ["2001:db8:77::/64", "fd00:10:1::/64"],
    # G44: eth4's zone has a static global prefix and takes no delegation
    "static": ["2001:db8:77::/64"],
    "pods": ["fd00:42::/104"],
}


def load(config):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as handle:
        json.dump(config, handle)
    sys.argv = ["router-prefix", handle.name]
    spec = importlib.util.spec_from_file_location(f"hook{len(config)}{id(config)}", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    os.unlink(handle.name)
    return module


def rule(body, comment):
    found = [line for line in body.splitlines() if f'comment "{comment}"' in line]
    assert len(found) == 1, (comment, body)
    return found[0]


def check(name, ok, detail=""):
    print(f"{'ok  ' if ok else 'FAIL'} {name}{': ' + str(detail) if not ok else ''}")
    if not ok:
        FAILED.append(name)


SCRIPT = sys.argv[1]
FAILED = []
hook = load(CONFIG)

current = "2001:db8:100::/56"
retired = {"2001:db8:200::/56": 0.0}
public, bodies = hook.render(current, [current], retired)
svc, src = bodies["inet router_svc"], bodies["netdev router_src"]

# G20: the service /64 of the current prefix
check("the service /64 is subnet 15 of the current prefix", public == "2001:db8:100:f::/64", public)

# G44 (E4): a zone's static global prefix passes both egress checks
check("router_svc holds the static set", "set static { type ipv6_addr; flags interval; auto-merge; elements = { 2001:db8:77::/64 } }" in svc, svc)
check("router_src holds the static set", "set static { type ipv6_addr; flags interval; auto-merge; elements = { 2001:db8:77::/64 } }" in src, src)
check("the forward egress check allows the static set", "ip6 saddr != @delegated ip6 saddr != @static counter reject" in rule(svc, "egress source, forward"))
check("the ingress egress check allows the static set", "ip6 saddr != @delegated ip6 saddr != @static ip6 saddr != { ::, fe80::/10, fd00:10:5::/64 }" in rule(src, "egress source"))

# G44, DP-K7 (E5): the delegated /64 of the zone without `fabric`, of the
# current and the retired prefix; never the fabric zone's
check(
    "off_limits holds the non-fabric zone's /64 of every live prefix",
    "set off_limits { type ipv6_addr; flags interval; auto-merge; elements = { 2001:db8:100:1::/64, 2001:db8:200:1::/64 } }" in src,
    src,
)
check("off_limits never holds the fabric zone's /64", "2001:db8:100:2::/64" not in src and "2001:db8:200:2::/64" not in src, src)
pods = rule(src, "pods off limits")
check("the pods chain drops a pod source to off_limits", "ip6 saddr { fd00:42::/104 } ip6 daddr @off_limits counter drop" in pods, pods)
check("the pods chain hooks egress on the non-fabric zone link only", 'type filter hook egress devices = { "eth2" } priority filter;' in src, src)

# no delegation: the sets are empty, the checks stay
_, empty = hook.render(None, [], {})
check("no delegation: off_limits is empty", "set off_limits { type ipv6_addr; flags interval; auto-merge;  }" in empty["netdev router_src"], empty["netdev router_src"])
check("no delegation: the static set still holds the static prefix", "elements = { 2001:db8:77::/64 }" in empty["inet router_svc"])

# a router that is no kube node renders no pods chain
plain = load({**CONFIG, "pods": []})
_, alone = plain.render(current, [current], {})
check("no pod CIDR: no pods chain", "pods off limits" not in alone["netdev router_src"] and "hook egress" not in alone["netdev router_src"], alone["netdev router_src"])
# every advertised zone a fabric zone: nothing off limits, no chain
fabric = load({**CONFIG, "zones": {"eth3": {"subnet": 2, "dns": None, "fabric": True}}})
_, open_ = fabric.render(current, [current], {})
check("only fabric zones: no pods chain", "hook egress" not in open_["netdev router_src"], open_["netdev router_src"])

# G30: a delegation that overlaps a static prefix is refused
check("a delegation over a zone's static prefix is refused", hook.delegated("2001:db8:77::/56 2001:db8:100::/56") == ["2001:db8:100::/56"])

if FAILED:
    sys.exit(f"router-prefix check: {len(FAILED)} failed: {FAILED}")
print("ROUTER_PREFIX_CHECK_OK")
