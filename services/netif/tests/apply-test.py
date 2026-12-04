# The table test of netif-apply (specs/netif.md N51; the contract's
# DP-N1 to DP-N5): the decision functions and the obligation list of
# apply.py, pure, with no network and no VM. `checks.netif-guard-logic`
# runs it. The suite `netif-guard` runs the same rows as real switches.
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


class Decisions(unittest.TestCase):
    def test_commit(self):
        for good in (None, L, B):
            self.assertEqual(apply.decide(True, [], B, good, good), "commit")
        row("commit", "clean, everything judged answers -> committed (any last good)")

    def test_unclean(self):
        for good in (None, L, B):
            self.assertEqual(apply.decide(False, [], B, good, good), "unclean")
        row("unclean", "not clean, everything answers -> unclean, nothing touched")

    def test_unchanged_passes(self):
        # DP-N3: the bundle is the last good one AND the active one
        for clean in (True, False):
            self.assertEqual(apply.decide(clean, FAIL, B, B, B), "unchanged")
        row("unchanged", "fails, last good == active == this bundle -> unchanged-unproven, exit 0")

    def test_unverified(self):
        for clean in (True, False):
            # first boot: no last good
            self.assertEqual(apply.decide(clean, FAIL, B, None, None), "unverified")
            # the last good bundle applied over another network: a change
            self.assertEqual(apply.decide(clean, FAIL, B, B, L), "unverified")
        row("unverified", "fails, no last good (or the last good one over another network) -> unverified")

    def test_rollback_then_bad(self):
        for clean in (True, False):
            self.assertEqual(apply.decide(clean, FAIL, B, L, L), "rollback")
        self.assertEqual(apply.decide_after_rollback(True, [], False), "bad")
        # the override never applies while the last good network answers
        self.assertEqual(apply.decide_after_rollback(True, [], True), "bad")
        row("rolled-back", "fails, L != B, L answers -> rolled-back, B marked bad (override inert)")

    def test_rollback_unclean_is_a_rollback(self):
        # DP-N4: the rollback apply was not clean, the last good network answers
        for leave in (False, True):
            self.assertEqual(apply.decide_after_rollback(False, [], leave), "bad-unclean")
        row("rolled-back-unclean", "the rollback apply is unclean, L answers -> rolled-back-unclean, B marked bad")

    def test_undecided_and_override(self):
        self.assertEqual(apply.decide_after_rollback(True, FAIL, False), "undecided")
        self.assertEqual(apply.decide_after_rollback(True, FAIL, True), "commit-unproven")
        row("undecided", "fails, L fails too -> undecided (guard.replaces == L: committed-unproven)")

    def test_rollback_failed(self):
        for leave in (False, True):
            self.assertEqual(apply.decide_after_rollback(False, FAIL, leave), "rollback-failed")
        row("rollback-failed", "only: the rollback apply is unclean AND L does not answer")

    def test_still_rolled_back(self):
        self.assertTrue(apply.still_bad(B, B, L))
        self.assertFalse(apply.still_bad(B, B, None))
        self.assertFalse(apply.still_bad(B, B, B))
        self.assertFalse(apply.still_bad("", B, L))
        self.assertFalse(apply.still_bad(L, B, L))
        row("still-rolled-back", "B marked bad, L != B -> B not tried")


def manifest(second_gateway="192.168.2.1", roles=None):
    """The fixture of the review's decision table: eth1 `uplink` is the
    deploy link with the default route; eth2 `second` has a gateway and no
    default; wlan0 roams."""
    return {
        "version": 2,
        "roles": roles or {"eth1": "deploy", "eth2": "watched", "wlan0": "exempt"},
        "addresses": [
            {"dev": "eth1", "address": "192.168.1.2/24"},
            {"dev": "eth2", "address": "192.168.2.2/24"},
            {"dev": "wlan0", "address": "192.168.9.2/24"},
        ],
        "gateways": [
            {"family": 4, "dev": "eth1", "address": "192.168.1.1"},
            {"family": 4, "dev": "eth2", "address": second_gateway},
            {"family": 4, "dev": "wlan0", "address": "192.168.9.1"},
        ],
        "defaults": [{"family": 4, "dev": "eth1", "source": "static", "gateway": "192.168.1.1"}],
        "targets": [{"kind": "tcp", "address": "192.0.2.10", "port": 22}],
    }


def answers(*down):
    """A fake probe: addresses hold; a path answers unless its link or
    its address is in `down`."""
    return lambda o: o["kind"] == "address" or not (o.get("dev") in down or o.get("address") in down)


def outcome(before_down, after_down, new=None, first_boot=False, same=False):
    """The verdict of one row: the old manifest is active (unless first
    boot), `before_down` is down before the change, `after_down` after."""
    old = manifest()
    new = new or manifest()
    before = None if first_boot else apply.snapshot(old, old["targets"], answers(*before_down))
    judged, skipped = apply.obligations(new, new["targets"], before)
    failed = apply.unmet(judged, answers(*after_down))
    good = None if first_boot else (B if same else L)
    active = None if first_boot else (B if same else L)
    return apply.decide(True, apply.failures_of(failed), B, good, active), skipped


class DecisionTable(unittest.TestCase):
    """The rows of the review (specs/evidence/2026-11-29/probe2-netif.md):
    every one must come out right under the hybrid rule."""

    def test_r1a_no_change_deploy_gateway_down(self):
        verdict, _ = outcome(["eth1"], ["eth1"], same=True)
        self.assertEqual(verdict, "unchanged")
        row("R1a", "no change, the deploy gateway is down -> unchanged-unproven, exit 0")

    def test_r1b_no_change_second_gateway_down(self):
        verdict, skipped = outcome(["eth2"], ["eth2"], same=True)
        self.assertEqual(verdict, "commit")
        self.assertIn("down before the change, not judged: no answer from 192.168.2.1 on eth2", skipped)
        row("R1b", "no change, the second gateway is down -> committed (not judged)")

    def test_r2_deploy_link_broken(self):
        for label, down in (("R2a renumbered wrong", ["192.168.1.1"]), ("R2b set down", ["eth1"])):
            verdict, _ = outcome([], down)
            self.assertEqual(verdict, "rollback", label)
        row("R2", "the deploy link is renumbered wrong or set down, the second link works -> rollback")

    def test_r3_second_link_broken_it_worked_before(self):
        for label, down in (("R3a renumbered wrong", ["192.168.2.1"]), ("R3b set down", ["eth2"])):
            verdict, _ = outcome([], down)
            self.assertEqual(verdict, "rollback", label)
        row("R3", "the second link worked before and is broken by the change -> rollback")

    def test_r4a_second_link_down_before(self):
        verdict, _ = outcome(["eth2"], ["eth2"])
        self.assertEqual(verdict, "commit")
        row("R4a", "the second link is set down, its gateway was down before -> committed")

    def test_r4b_good_change_during_an_outage_elsewhere(self):
        new = manifest()
        new["addresses"].append({"dev": "eth1", "address": "192.168.1.3/24"})
        verdict, _ = outcome(["eth2"], ["eth2"], new=new)
        self.assertEqual(verdict, "commit")
        row("R4b", "a good change while the second gateway is down -> committed")

    def test_r4c_renumbered_path_is_a_new_obligation(self):
        # the old gateway was down; the renumbered link names another one,
        # which is a new path and must answer
        verdict, skipped = outcome(["192.168.2.1"], ["192.168.2.77"], new=manifest(second_gateway="192.168.2.77"))
        self.assertEqual(verdict, "rollback")
        self.assertEqual([line for line in skipped if "eth2" in line], [])
        row("R4c", "the second link renumbered wrong while its old gateway was down -> rollback (a new path)")

    def test_r6_deploy_link_changed_during_its_own_outage(self):
        for label, down in (("R6a renumbered", ["192.168.1.1"]), ("R6b set down", ["eth1"]), ("R6c a good change", ["192.168.1.1"])):
            verdict, skipped = outcome(["192.168.1.1"], down)
            # the deploy link is judged whatever was down before
            self.assertEqual(verdict, "rollback", label)
            self.assertEqual([line for line in skipped if "eth1" in line], [], label)
        # ... and the last good network fails too: undecided, the old network stays
        self.assertEqual(apply.decide_after_rollback(True, FAIL, False), "undecided")
        row("R6", "a change of the deploy link during a deploy-side outage -> rollback, then undecided (the price: R6c is refused too)")

    def test_r5_first_boot(self):
        self.assertEqual(outcome([], [], first_boot=True)[0], "commit")
        # no "before": everything is judged
        self.assertEqual(outcome([], ["eth2"], first_boot=True)[0], "unverified")
        self.assertEqual(outcome([], ["eth1"], first_boot=True)[0], "unverified")
        row("R5", "first boot: all up -> committed; any path down -> unverified, nothing recorded as good")


class Roles(unittest.TestCase):
    def test_exempt_link_is_not_judged(self):
        judged, skipped = apply.obligations(manifest(), manifest()["targets"], None)
        self.assertFalse([o for o in judged if o.get("dev") == "wlan0"])
        self.assertIn("exempt link, not judged: no answer from 192.168.9.1 on wlan0", skipped)
        print("FINDING roles: an exempt link has no obligation, not even its address")

    def test_required_link_is_proven_alone(self):
        roles = {"eth1": "deploy", "eth2": "required", "wlan0": "exempt"}
        new = manifest(roles=roles)
        before = apply.snapshot(new, new["targets"], answers("eth2"))
        judged, skipped = apply.obligations(new, new["targets"], before)
        self.assertIn({"kind": "neigh", "dev": "eth2", "address": "192.168.2.1"}, judged)
        self.assertFalse([line for line in skipped if "eth2" in line])
        print("FINDING roles: a required link is judged though it was down before")

    def test_target_without_a_link_is_watched(self):
        new = manifest()
        down_before = apply.snapshot(new, new["targets"], answers("192.0.2.10"))
        judged, skipped = apply.obligations(new, new["targets"], down_before)
        self.assertNotIn({"kind": "tcp", "address": "192.0.2.10", "port": 22}, judged)
        up_before = apply.snapshot(new, new["targets"], answers())
        judged, _ = apply.obligations(new, new["targets"], up_before)
        self.assertIn({"kind": "tcp", "address": "192.0.2.10", "port": 22}, judged)
        print("FINDING roles: a declared target is judged before and after")

    def test_required_target_is_always_judged(self):
        """A target declared `required` blocks a change while it is down
        (the proof against a spoofed gateway, H21)."""
        new = manifest()
        new["targets"] = [{**target, "required": True} for target in new["targets"]]
        down_before = apply.snapshot(new, new["targets"], answers("192.0.2.10"))
        judged, skipped = apply.obligations(new, new["targets"], down_before)
        self.assertIn({"kind": "tcp", "address": "192.0.2.10", "port": 22, "required": True}, judged)
        self.assertFalse([line for line in skipped if "192.0.2.10" in line])

    def test_every_path_on_its_own(self):
        # no pooled "any": one dead path of the deploy link fails though another link answers
        judged, _ = apply.obligations(manifest(), manifest()["targets"], None)
        self.assertEqual([o["kind"] for o in judged], ["address", "address", "neigh", "neigh", "default", "tcp"])
        left = apply.unmet(judged, answers("eth1"))
        self.assertEqual(sorted(o["kind"] for o in left), ["default", "neigh"])
        self.assertEqual(
            sorted(apply.failures_of(left)),
            ["no IPv4 default route from static on eth1, or its gateway does not answer", "no answer from 192.168.1.1 on eth1"],
        )

    def test_snapshot_asks_twice(self):
        calls = []

        def flaky(o):
            calls.append(o["kind"])
            return len(calls) % 2 == 0

        got = apply.snapshot({"gateways": [{"family": 4, "dev": "eth1", "address": "192.168.1.1"}]}, [], flaky)
        self.assertEqual(list(got.values()), [True])
        self.assertEqual(len(calls), 2)

    def test_only_own_evidence(self):
        # every obligation names a netif link or a declared target
        judged, _ = apply.obligations(manifest(), manifest()["targets"], None)
        for o in judged:
            self.assertTrue("dev" in o or o["kind"] in ("tcp", "ping"))

    def test_duplicates_once(self):
        twice = manifest()
        twice["gateways"] = twice["gateways"] * 2
        judged, _ = apply.obligations(twice, twice["targets"] * 2, None)
        self.assertEqual(len(judged), 6)


EMPTY = {"version": 2, "physical": [], "addresses": [], "gateways": [], "defaults": [], "targets": []}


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
    def test_retry_timer(self):
        """DP-N3, DP-N5: what the retry timer does."""

        def never():
            raise AssertionError("the network is not probed here")

        # a killed transaction is recovered, whatever the status says
        for outcome in (None, "pending", "committed", "undecided"):
            self.assertEqual(apply.retry_step(outcome, B, never), "recover")
        # a fault outside: tried again only when the active network answers
        for outcome in ("undecided", "unchanged-unproven"):
            self.assertEqual(apply.retry_step(outcome, "", lambda: True), "prove")
            self.assertEqual(apply.retry_step(outcome, "", lambda: False), "wait")
        # a decided outcome is the owner's: never applied again by a timer
        for outcome in (None, "committed", "rolled-back", "rolled-back-unclean", "still-rolled-back", "unverified", "unclean", "rollback-failed", "interrupted", "interrupted-rolled-back", "committed-unproven", "unguarded"):
            self.assertEqual(apply.retry_step(outcome, "", never), "nothing")

    def test_unknown_version_is_no_manifest(self):
        import json
        import os
        import tempfile

        with tempfile.TemporaryDirectory() as bundle:
            with open(os.path.join(bundle, "manifest.json"), "w") as file:
                json.dump({"version": 1}, file)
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
