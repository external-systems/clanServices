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
closed = hook.closed_subnets(current, retired)
check("the closed /64s: the non-fabric zone's of every live prefix", closed == ["2001:db8:100:1::/64", "2001:db8:200:1::/64"], closed)
check("no delegation: nothing closed", hook.closed_subnets(None, {}) == [])
check("no netdev egress chain and no off_limits set (Cilium's redirect skips it)", "hook egress" not in src and "off_limits" not in src, src)
check("no delegation: the static set still holds the static prefix", "elements = { 2001:db8:77::/64 }" in hook.render(None, [], {})[1]["inet router_svc"])


class FakeIp:
    """`ip -6 rule` at the hook's priority: what is there, what ran."""

    def __init__(self, rules):
        self.rules, self.ran = rules, []

    def __call__(self, argv, **_):
        class Done:
            returncode, stdout, stderr = 0, "", ""

        if argv[:4] == ["ip", "-6", "-j", "rule"]:
            Done.stdout = json.dumps(self.rules)
        else:
            self.ran.append(" ".join(argv[3:]))
        return Done()


# DP-K7 (G44): one prohibit rule per pod CIDR and closed /64; a stale or
# foreign rule at the priority goes; a rule that is right stays
fake = FakeIp([
    {"priority": 80, "src": "fd00:42::", "srclen": 104, "dst": "2001:db8:100:1::", "dstlen": 64, "action": "prohibit"},
    {"priority": 80, "src": "fd00:42::", "srclen": 104, "dst": "2001:db8:300:1::", "dstlen": 64, "action": "prohibit"},
    {"priority": 80, "src": "all", "dst": "2001:db8:100:1::", "dstlen": 64, "table": "main"},
])
hook.subprocess.run = fake
added, removed = hook.sync_rules(closed)
check("sync_rules adds the missing rule", fake.ran.count("add pref 80 from fd00:42::/104 to 2001:db8:200:1::/64 prohibit") == 1 and added == ["2001:db8:200:1::/64"], fake.ran)
check("sync_rules removes a retired /64 and a foreign rule at its priority", "del pref 80 from fd00:42::/104 to 2001:db8:300:1::/64" in fake.ran and "del pref 80 from ::/0 to 2001:db8:100:1::/64" in fake.ran and len(removed) == 2, fake.ran)
check("sync_rules keeps a rule that is right", not any("2001:db8:100:1::/64" in line and "fd00:42::/104" in line for line in fake.ran), fake.ran)
fake = FakeIp([])
hook.subprocess.run = fake
check("nothing closed: no rule", hook.sync_rules([]) == ([], []) and fake.ran == [], fake.ran)

# G30: a delegation that overlaps a static prefix is refused
check("a delegation over a zone's static prefix is refused", hook.delegated("2001:db8:77::/56 2001:db8:100::/56") == ["2001:db8:100::/56"])

if FAILED:
    sys.exit(f"router-prefix check: {len(FAILED)} failed: {FAILED}")
print("ROUTER_PREFIX_CHECK_OK")
