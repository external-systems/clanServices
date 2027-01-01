"""What the program decides to change, without a kernel."""
import importlib.util
import os
import pathlib
import tempfile
import unittest
import unittest.mock

SOURCE = os.environ.get("PUBLIC_ENTRY", str(pathlib.Path(__file__).parent.parent / "public-entry.py"))
spec = importlib.util.spec_from_file_location("public_entry", SOURCE)
program = importlib.util.module_from_spec(spec)
spec.loader.exec_module(program)

OWN, E1, E2, E3 = (f"fd7a:115c:a1e0::{n}" for n in (1, 8, 9, 10))
NODE = {
    "node": True,
    "entry": False,
    "entryAsnBase": 4220000000,
    "tunnel": "pe0",
    "replyLinks": ["pr0", "pr1", "pr2"],
    "mtu": 1320,
    "pools": ["203.0.113.10/32", "2001:db8:1::100/120"],
    "podRanges": ["10.1.0.0/16", "fd10:1::/56"],
    "replyTable": 7200,
    "selfReplyTable": 7300,
    "selfLink": "peo",
    "selfSource4": "10.255.77.1",
    "selfSource6": "fd00:5e1f::3",
    "uplink": "public",
}
ENTRY = {**NODE, "node": False, "entry": True}
BOTH = {**NODE, "entry": True}
PREFERENCES = {79, 80, 81, 90, 91, 5280, 5281}


def links(wanted):
    """The devices as `ip -d -j link` prints them."""
    return [{"ifname": n, "mtu": m, "linkinfo": {"info_data": {"local": lo, "remote": "any" if r == "::" else r}}} for n, (lo, r, m) in wanted.items()]


class PublicEntry(unittest.TestCase):
    def test_nothing_changes_when_nothing_changed(self):
        for settings in (NODE, ENTRY, BOTH):
            wanted = program.tunnels(settings, OWN, [E1, E2])
            self.assertEqual(program.tunnel_commands(wanted, program.held_tunnels(links(wanted), settings)), [])
            rules = program.rules(settings, wanted, "held")
            self.assertEqual(program.rule_commands(rules, rules, PREFERENCES), [])

    def test_an_entry_keeps_its_device(self):
        held = program.tunnels(NODE, OWN, [E1, E2])
        self.assertEqual((held["pr0"][1], held["pr1"][1]), (E1, E2))
        gone = program.tunnels(NODE, OWN, [E2], held)
        self.assertEqual(program.tunnel_commands(gone, held), [["link", "del", "pr0"]])
        # the first name is free again: a new entry takes it, E2 stays
        new = program.tunnels(NODE, OWN, [E3, E2], gone)
        self.assertEqual((new["pr0"][1], new["pr1"][1]), (E3, E2))

    def test_too_many_entries_change_nothing(self):
        with self.assertRaises(ValueError):
            program.tunnels(NODE, OWN, [E1, E2, E3, OWN])

    def test_a_new_own_address_makes_every_device_again(self):
        held = program.tunnels(NODE, OWN, [E1])
        commands = program.tunnel_commands(program.tunnels(NODE, "fd7a:115c:a1e0::7", [E1], held), held)
        self.assertEqual([c[1] for c in commands], ["del", "add", "set"] * 2)

    def test_an_entry_has_no_reply_device(self):
        self.assertEqual(set(program.tunnels(ENTRY, OWN, [E1, E2])), {"pe0"})

    def test_an_entry_outside_the_cluster_needs_no_rule(self):
        self.assertEqual(program.rules(ENTRY, ["pe0"], "held"), [])

    def test_own_pods_answer_by_the_holder(self):
        def answers(state):
            return {pref for _, pref, _, _ in program.rules(BOTH, ["pe0", "pr0"], state) if pref in (79, 90, 91)}
        self.assertEqual([answers(s) for s in ("held", "unset", "yielding")], [{90}] * 3)
        self.assertEqual([answers(s) for s in ("staged", "released")], [{79, 90}] * 2)

    def test_the_holder_is_preferred(self):
        order = ["held", "yielding", "staged", "unset", "released"]
        self.assertEqual(sorted(program.METRICS, key=program.METRICS.get), order)

    def test_every_entry_has_a_number_of_its_own(self):
        first, last = (program.as_number(BOTH, a) for a in ("100.64.0.0", "100.127.255.255"))
        self.assertEqual((first, last), (4220000000, 4220000000 + 2**22 - 1))

    def test_a_list_without_our_devices(self):
        # what `ip` prints before the kernel knows the tunnel's type
        self.assertEqual(program.held_tunnels([{}, {}, {"ifname": "ip6tnl0", "mtu": 1452}], NODE), {})

    def test_rules_of_others_stay(self):
        others = [("-4", 5270, (), 52), ("-4", 0, (), "local")]
        self.assertEqual(program.rule_commands([], others, PREFERENCES), [])

    def test_the_answers_to_own_pods_go_back_in(self):
        """Before the kernel's own table (100), whoever holds the addresses."""
        for state in program.METRICS:
            found = program.rules(BOTH, ["pe0"], state)
            self.assertIn(("-4", 80, ("to", "10.255.77.1/32", "iif", "public"), 7300), found)
            self.assertIn(("-6", 80, ("to", "fd00:5e1f::3/128", "iif", "public"), 7300), found)

    def test_new_rules_come_before_old_ones_go(self):
        commands = program.rule_commands(program.rules(BOTH, ["pe0"], "held"), program.rules(NODE, ["pe0"], "held"), PREFERENCES)
        verbs = [c[2] for c in commands]
        self.assertEqual(verbs, sorted(verbs))

    def test_rules_as_ip_prints_them(self):
        shown = [{"priority": 81, "src": "203.0.113.10", "iif": "pe0", "table": "main"}, {"priority": 91, "src": "203.0.113.0", "srclen": 24, "table": "7200"}]
        self.assertEqual(program.held_rules(shown, "-4"), [("-4", 81, ("from", "203.0.113.10/32", "iif", "pe0"), "main"), ("-4", 91, ("from", "203.0.113.0/24"), 7200)])

    def test_the_frr_template(self):
        template = "router bgp 1\n bgp router-id @ROUTER_ID@\n@ENTRIES@\nexit\n"
        self.assertEqual(program.frr_config(template, NODE, "100.64.0.1", [], "unset"), "router bgp 1\n bgp router-id 100.64.0.1\nexit\n")
        self.assertIn(f" neighbor {E1} peer-group ENTRIES\n", program.frr_config(template, NODE, "100.64.0.1", [E1], "unset"))
        with self.assertRaises(ValueError):
            program.frr_config("router bgp 1\n", NODE, "100.64.0.1", [], "unset")
        both = program.frr_config("router bgp @ASN@\n metric @METRIC@\n" + template, BOTH, "100.64.0.1", [E1], "held")
        self.assertNotIn("@", both)
        self.assertIn("router bgp 4220000001\n metric 10\n", both)

    def test_a_drain_marks_only_what_the_machine_sends(self):
        sent = "route-map TO-ENTRY permit 10\n match as-path OWN\nexit\n"
        own = "route-map OWN permit 10\n match ip address prefix-list PUBLIC4\nexit\n"
        template = "route-map FROM-ENTRY permit 10\nexit\n" + sent + own + "router bgp 1\n bgp router-id @ROUTER_ID@\n@ENTRIES@\nexit\n"
        plain, drained = (program.frr_config(template, NODE, "100.64.0.1", [E1], "unset", drained) for drained in (False, True))
        self.assertNotIn("graceful-shutdown", plain)
        # the same lines as in the running configuration, or a reload undoes it
        marked = plain.replace("TO-ENTRY permit 10\n", "TO-ENTRY permit 10\n set community graceful-shutdown additive\n")
        self.assertEqual(drained, marked.replace("OWN permit 10\n", "OWN permit 10\n set local-preference 0\n"))

    def test_a_drain_outlives_a_reload(self):
        with tempfile.TemporaryDirectory() as place:
            settings = {"vtysh": "vtysh", "drained": f"{place}/drained", "frrConfig": f"{place}/frr.conf"}
            pathlib.Path(settings["frrConfig"]).write_text("route-map TO-ENTRY permit 10\nexit\n")
            with unittest.mock.patch.object(program.subprocess, "run") as run:
                run.return_value.returncode = 0
                self.assertTrue(program.drain(settings))
            said = run.call_args.args[0][2::2]
            self.assertEqual(said[1:3], ["route-map TO-ENTRY permit 10", program.DRAIN["TO-ENTRY"]])
            self.assertIn("clear bgp ipv6 unicast * soft out", said)
            self.assertNotIn("clear bgp ipv6 unicast ::1 soft in", said)
            self.assertTrue(pathlib.Path(settings["drained"]).exists())

    def test_the_nodes_are_told_at_once(self):
        """After the metric, in the same call, FRR is made to send it."""
        with unittest.mock.patch.object(program.subprocess, "run") as run:
            program.say({"vtysh": "vtysh"}, "held")
        words = run.call_args.args[0][2::2]
        self.assertEqual(words[2:4], ["set metric 10", "end"])
        self.assertEqual(words[4:], ["clear bgp ipv4 unicast * soft out", "clear bgp ipv6 unicast * soft out"])

    def test_who_is_no_root_waits_for_root(self):
        with tempfile.TemporaryDirectory() as place:
            settings = {name: f"{place}/{name}" for name in ("stateFile", "applied")}
            self.assertEqual(program.held_state(settings), "unset")
            self.assertTrue(program.put_state(settings, "released"))
            # a shorter word leaves nothing of the longer one
            self.assertTrue(program.put_state(settings, "held"))
            self.assertEqual(pathlib.Path(settings["stateFile"]).read_text(), "held\n")
            self.assertFalse(program.put_state(settings, "held"))
            self.assertFalse(program.wait_applied(settings, "held", seconds=0.1))
            pathlib.Path(settings["applied"]).write_text("held\n")
            self.assertTrue(program.wait_applied(settings, "held", seconds=0.1))
            pathlib.Path(settings["stateFile"]).write_text("rubbish\n")
            self.assertEqual(program.held_state(settings), "unset")

    def test_without_peers_nobody_is_let_in(self):
        self.assertEqual(program.nft_commands("t", []), "flush set inet t peers6\n")


if __name__ == "__main__":
    unittest.main()
