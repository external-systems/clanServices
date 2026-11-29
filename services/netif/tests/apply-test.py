# The table test of netif-apply (specs/design-netif.md §3.2, step 5):
# the decision functions and the obligation list of apply.py, pure,
# with no network and no VM. `checks.netif-guard-logic` runs it.
#
#   python3 apply-test.py <apply.py>
#
# Prints one FINDING line per row and NETIF_GUARD_LOGIC_OK at the end.
import importlib.util
import sys
import unittest

spec = importlib.util.spec_from_file_location("netif_apply", sys.argv.pop(1))
apply = importlib.util.module_from_spec(spec)
spec.loader.exec_module(apply)

B = "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-netif-bundle"
L = "/nix/store/llllllllllllllllllllllllllllllll-netif-bundle"
FAIL = ["no answer from 192.0.2.1 on eth1"]


def row(number, text):
    print(f"FINDING row {number}: {text}")


class DecisionTable(unittest.TestCase):
    """The eight rows of the table in specs/design-netif.md §3.2."""

    def test_row1_commit(self):
        for good in (None, L, B):
            self.assertEqual(apply.decide(True, [], B, good), "commit")
        row(1, "clean, obligations pass -> committed (any last good)")

    def test_row2_unclean(self):
        for good in (None, L, B):
            self.assertEqual(apply.decide(False, [], B, good), "unclean")
        row(2, "not clean, obligations pass -> unclean, nothing touched")

    def test_row3_unverified(self):
        for clean in (True, False):
            self.assertEqual(apply.decide(clean, FAIL, B, None), "unverified")
            self.assertEqual(apply.decide(clean, FAIL, B, B), "unverified")
        row(3, "obligations fail, no last good or last good == this -> unverified")

    def test_row4_rollback_then_bad(self):
        for clean in (True, False):
            self.assertEqual(apply.decide(clean, FAIL, B, L), "rollback")
        self.assertEqual(apply.decide_after_rollback(True, [], False), "bad")
        # the override never applies while the last good network answers
        self.assertEqual(apply.decide_after_rollback(True, [], True), "bad")
        row(4, "fail, L != B, L passes -> rolled-back, B marked bad (override inert)")

    def test_row5_undecided(self):
        self.assertEqual(apply.decide_after_rollback(True, FAIL, False), "undecided")
        row(5, "fail, L fails too -> undecided, the kernel stays on L")

    def test_row5o_override(self):
        self.assertEqual(apply.decide_after_rollback(True, FAIL, True), "commit-unproven")
        row("5o", "fail, L fails too, guard.replaces == L -> committed-unproven")

    def test_row6_rollback_failed(self):
        for failures in ([], FAIL):
            for leave in (False, True):
                self.assertEqual(apply.decide_after_rollback(False, failures, leave), "rollback-failed")
        row(6, "the rollback apply fails -> rollback-failed (only proven here)")

    def test_row7_still_rolled_back(self):
        self.assertTrue(apply.still_bad(B, B, L))
        self.assertFalse(apply.still_bad(B, B, None))
        self.assertFalse(apply.still_bad(B, B, B))
        self.assertFalse(apply.still_bad("", B, L))
        self.assertFalse(apply.still_bad(L, B, L))
        row(7, "B marked bad, L != B -> still-rolled-back, B not tried")


STATIC = {
    "version": 1,
    "physical": ["eth1"],
    "addresses": [
        {"dev": "eth1", "address": "192.0.2.2/24"},
        {"dev": "eth1", "address": "2001:db8::2/64"},
    ],
    "gateways": [
        {"family": 4, "dev": "eth1", "address": "192.0.2.1"},
        {"family": 6, "dev": "eth1", "address": "2001:db8::1"},
    ],
    "defaults": [
        {"family": 4, "dev": "eth1", "source": "static", "gateway": "192.0.2.1"},
        {"family": 6, "dev": "eth1", "source": "static", "gateway": "2001:db8::1"},
    ],
    "targets": [{"kind": "tcp", "address": "192.0.2.10", "port": 22}],
}
DHCP = {
    "version": 1,
    "physical": ["eth1"],
    "addresses": [],
    "gateways": [],
    "defaults": [{"family": 4, "dev": "eth1", "source": "dhcp"}],
    "targets": [],
}
EMPTY = {"version": 1, "physical": [], "addresses": [], "gateways": [], "defaults": [], "targets": []}


DUAL_WAN = {
    "version": 1,
    "physical": ["eth1", "eth2"],
    "addresses": [
        {"dev": "eth1", "address": "2001:db8:a::2/64"},
        {"dev": "eth2", "address": "2001:db8:b::2/64"},
    ],
    "gateways": [
        {"family": 6, "dev": "eth1", "address": "2001:db8:a::1"},
        {"family": 6, "dev": "eth2", "address": "2001:db8:b::1"},
    ],
    "defaults": [{"family": 4, "dev": "eth1", "source": "dhcp"}],
    "leases": [{"family": 4, "dev": "eth1"}, {"family": 4, "dev": "eth2"}],
    "targets": [],
}


def wan_alive(*alive):
    """A fake probe: addresses hold; a path answers when its link is in `alive`."""
    return lambda o: o["kind"] == "address" or o.get("dev") in alive


class Obligations(unittest.TestCase):
    def test_static_dual_stack(self):
        got = apply.obligations(STATIC, STATIC["targets"])
        kinds = [o["kind"] for o in got]
        self.assertEqual(kinds, ["address", "address", "any", "any", "tcp"])
        self.assertIn({"kind": "neigh", "dev": "eth1", "address": "192.0.2.1"}, got[2]["options"])
        self.assertIn({"kind": "tcp", "address": "192.0.2.10", "port": 22}, got)
        print(f"FINDING obligations static: {len(got)}")

    def test_dhcp_default(self):
        got = apply.obligations(DHCP, [])
        self.assertEqual(got, [{"kind": "any", "family": 4, "options": [{"kind": "default", "family": 4, "dev": "eth1", "source": "dhcp"}]}])
        print("FINDING obligations dhcp: one learned default, its gateway asked at run time")

    def test_nothing_declared(self):
        self.assertEqual(apply.obligations(EMPTY, []), [])
        print("FINDING obligations empty: nothing to test")

    def test_duplicates_once(self):
        twice = dict(STATIC, targets=STATIC["targets"] * 2, gateways=STATIC["gateways"] * 2)
        got = apply.obligations(twice, twice["targets"])
        self.assertEqual(len(got), 5)
        self.assertEqual(len(got[2]["options"]), 2)

    def test_only_own_evidence(self):
        # I5: every obligation names a netif link or a declared target
        for o in apply.obligations(STATIC, STATIC["targets"]):
            for x in o.get("options", [o]):
                self.assertTrue("dev" in x or x["kind"] in ("tcp", "ping"))


class Reachability(unittest.TestCase):
    """N51 (round 73): the guard proves reachability, not every path."""

    def test_both_wans_up(self):
        pending = apply.obligations(DUAL_WAN, [])
        self.assertEqual(apply.unmet(pending, wan_alive("eth1", "eth2")), [])
        print("FINDING dual WAN, both up: committed")

    def test_one_wan_dead(self):
        pending = apply.obligations(DUAL_WAN, [])
        self.assertEqual(apply.unmet(pending, wan_alive("eth2")), [])
        self.assertEqual(apply.unmet(pending, wan_alive("eth1")), [])
        print("FINDING dual WAN, one dead: committed (either one)")

    def test_both_wans_dead(self):
        pending = apply.obligations(DUAL_WAN, [])
        left = apply.unmet(pending, wan_alive())
        self.assertEqual([(o["kind"], o["family"]) for o in left], [("any", 4), ("any", 6)])
        text = apply.failures_of(left)
        self.assertIn("no IPv4 default route from dhcp on eth1, or its gateway does not answer", text)
        self.assertIn("no IPv4 DHCP lease with a default route on eth2, or its gateway does not answer", text)
        self.assertIn("no answer from 2001:db8:a::1 on eth1", text)
        self.assertIn("no IPv6 path out works (2 declared)", text)
        print("FINDING dual WAN, both dead: exit 4, every path named")

    def test_addresses_still_all(self):
        pending = apply.obligations(DUAL_WAN, [])
        left = apply.unmet(pending, lambda o: o["kind"] != "address" or o["dev"] != "eth2")
        self.assertEqual(left, [{"kind": "address", "dev": "eth2", "address": "2001:db8:b::2/64"}])
        print("FINDING dual WAN, a required link lost its address: refused")


class Describe(unittest.TestCase):
    def test_texts(self):
        cases = [
            ({"kind": "address", "dev": "eth1", "address": "192.0.2.2/24"}, "address 192.0.2.2/24 is not usable on eth1"),
            (
                {"kind": "default", "family": 4, "dev": "eth1", "source": "dhcp"},
                "no IPv4 default route from dhcp on eth1, or its gateway does not answer",
            ),
            ({"kind": "lease", "family": 4, "dev": "eth2"}, "no IPv4 DHCP lease with a default route on eth2, or its gateway does not answer"),
            ({"kind": "tcp", "address": "192.0.2.10", "port": 22}, "no answer from 192.0.2.10 port 22"),
            ({"kind": "ping", "address": "192.0.2.8"}, "no answer from 192.0.2.8 (ping)"),
            ({"kind": "neigh", "dev": "eth1", "address": "192.0.2.1"}, "no answer from 192.0.2.1 on eth1"),
        ]
        for obligation, text in cases:
            self.assertEqual(apply.describe(obligation), text)


class Manifest(unittest.TestCase):
    def test_unknown_version_is_no_manifest(self):
        import json
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as bundle:
            with open(os.path.join(bundle, "manifest.json"), "w") as file:
                json.dump({"version": 99}, file)
            self.assertIsNone(apply.read_manifest(bundle))
            with open(os.path.join(bundle, "manifest.json"), "w") as file:
                json.dump(EMPTY, file)
            self.assertEqual(apply.read_manifest(bundle), EMPTY)
        self.assertIsNone(apply.read_manifest("/nonexistent"))


if __name__ == "__main__":
    result = unittest.main(exit=False, verbosity=1).result
    if not result.wasSuccessful():
        sys.exit(1)
    print("NETIF_GUARD_LOGIC_OK")
