"""What the program decides to change, without a kernel."""
import importlib.util
import os
import pathlib
import unittest

SOURCE = os.environ.get("PUBLIC_ENTRY", str(pathlib.Path(__file__).parent.parent / "public-entry.py"))
spec = importlib.util.spec_from_file_location("public_entry", SOURCE)
program = importlib.util.module_from_spec(spec)
spec.loader.exec_module(program)

OWN, E1, E2, E3 = (f"fd7a:115c:a1e0::{n}" for n in (1, 8, 9, 10))
NODE = {
    "role": "node",
    "ownPods": True,
    "tunnel": "pe0",
    "replyLinks": ["pr0", "pr1", "pr2"],
    "mtu": 1320,
    "pools": ["203.0.113.10/32", "2001:db8:1::100/120"],
    "podRanges": ["10.1.0.0/16", "fd10:1::/56"],
    "replyTable": 7200,
    "selfReplyTable": 7300,
    "selfLink": "peo",
}
ENTRY = {**NODE, "role": "entry"}
PREFERENCES = {80, 81, 91, 5280, 5281}


def links(wanted):
    """The devices as `ip -d -j link` prints them."""
    return [{"ifname": n, "mtu": m, "linkinfo": {"info_data": {"local": lo, "remote": "any" if r == "::" else r}}} for n, (lo, r, m) in wanted.items()]


class PublicEntry(unittest.TestCase):
    def test_nothing_changes_when_nothing_changed(self):
        for settings in (NODE, ENTRY):
            wanted = program.tunnels(settings, OWN, [E1, E2])
            self.assertEqual(program.tunnel_commands(wanted, program.held_tunnels(links(wanted), settings)), [])
            rules = program.rules(settings)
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

    def test_a_reply_device_has_room_for_the_ethernet_header(self):
        wanted = program.tunnels(NODE, OWN, [E1])
        self.assertEqual((wanted["pe0"][2], wanted["pr0"][2]), (1320, 1334))

    def test_an_entry_has_no_reply_device(self):
        self.assertEqual(set(program.tunnels(ENTRY, OWN, [E1, E2])), {"pe0"})

    def test_an_entry_outside_the_cluster_needs_no_rule(self):
        self.assertEqual(program.rules({**ENTRY, "ownPods": False}), [])

    def test_a_list_without_our_devices(self):
        # what `ip` prints before the kernel knows the tunnel's type
        self.assertEqual(program.held_tunnels([{}, {}, {"ifname": "ip6tnl0", "mtu": 1452}], NODE), {})

    def test_rules_of_others_stay(self):
        others = [("-4", 5270, (), 52), ("-4", 0, (), "local")]
        self.assertEqual(program.rule_commands([], others, PREFERENCES), [])

    def test_new_rules_come_before_old_ones_go(self):
        commands = program.rule_commands(program.rules(ENTRY), program.rules(NODE), PREFERENCES)
        verbs = [c[2] for c in commands]
        self.assertEqual(verbs, sorted(verbs))

    def test_rules_as_ip_prints_them(self):
        shown = [{"priority": 81, "src": "203.0.113.10", "iif": "pe0", "table": "main"}, {"priority": 91, "src": "203.0.113.0", "srclen": 24, "table": "7200"}]
        self.assertEqual(program.held_rules(shown, "-4"), [("-4", 81, ("from", "203.0.113.10/32", "iif", "pe0"), "main"), ("-4", 91, ("from", "203.0.113.0/24"), 7200)])

    def test_the_frr_template(self):
        template = "router bgp 1\n bgp router-id @ROUTER_ID@\n@ENTRIES@\nexit\n"
        self.assertEqual(program.frr_config(template, "100.64.0.1", []), "router bgp 1\n bgp router-id 100.64.0.1\nexit\n")
        self.assertIn(f" neighbor {E1} peer-group ENTRIES\n", program.frr_config(template, "100.64.0.1", [E1]))
        with self.assertRaises(ValueError):
            program.frr_config("router bgp 1\n", "100.64.0.1", [])

    def test_without_peers_nobody_is_let_in(self):
        self.assertEqual(program.nft_commands("t", []), "flush set inet t peers6\n")


if __name__ == "__main__":
    unittest.main()
