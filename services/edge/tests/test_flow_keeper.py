"""The flow keeper's decisions, against a small model of the kernel."""
import importlib.util
import ipaddress
import os
import pathlib
import unittest

SOURCE = os.environ.get("FLOW_KEEPER", str(pathlib.Path(__file__).parent.parent / "flow-keeper.py"))
spec = importlib.util.spec_from_file_location("flow_keeper", SOURCE)
keeper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(keeper)

CONFIG = {"table": 7400, "pref": 82, "idleSeconds": 20, "selfHop": "fd00:5e1f::1", "tailnetLink": "tailscale0", "pools": ["203.0.113.0/24", "2001:db8:f::/64"], "uplinks": ["up0"]}
POOLS = [ipaddress.ip_network(pool) for pool in CONFIG["pools"]]
A, B, C = (("fd7a:115c:a1e0::1", "t0"), ("fd7a:115c:a1e0::2", "t0"), ("fd7a:115c:a1e0::3", "t0"))
SELF = ("fd00:5e1f::1", "peo")
V4, V6 = "203.0.113.10/32", "2001:db8:f::10/128"


class Kernel:
    """Nexthop objects and the keeper's table, as `ip -j` prints them."""

    def __init__(self, own=None):
        self.own, self.nexthops, self.routes, self.busy = own, {}, {}, set()

    def do(self, command):
        what, verb = command[0], command[1]
        if what == "group":
            self.nexthops[verb] = list(reversed(command[2]))
        elif what == "route" and verb == "del":
            del self.routes[command[2]]
        elif what == "route":
            self.routes[command[2]] = int(command[command.index("nhid") + 1])
        elif verb == "del":
            self.delete(int(command[3]))
        else:
            number = int(command[3])
            assert (number in self.nexthops) == (verb == "replace"), command
            self.nexthops[number] = (command[command.index("via") + 1], command[command.index("dev") + 1])

    def delete(self, number):
        self.nexthops.pop(number, None)
        for group, members in list(self.nexthops.items()):
            if isinstance(members, list) and number in members:
                members.remove(number)
                if not members:
                    self.delete(group)
        self.routes = {dst: group for dst, group in self.routes.items() if group != number}

    def held(self):
        nexthops = [
            {"id": i, "group": [{"id": m} for m in n]} if isinstance(n, list) else {"id": i, "gateway": n[0], "dev": n[1]}
            for i, n in self.nexthops.items()
        ]
        return keeper.held_groups(nexthops, [{"dst": d.split("/")[0], "nhid": g} for d, g in self.routes.items()])

    def sync(self, wanted):
        def idle(_):
            return [0 if slot in self.busy else 60 for slot in range(keeper.SLOTS)]

        commands, self.waiting = keeper.plan(wanted, *self.held(), CONFIG, self.own, idle)
        for command in commands:
            self.do(command)
        return commands

    def nodes(self, host):
        """Slot -> node, by the name every entry knows it by."""
        return [keeper.identity(hop, self.own, CONFIG["selfHop"]) for _, hop in self.held()[0][host][1]]


class FlowKeeper(unittest.TestCase):
    def setUp(self):
        self.kernel = Kernel()

    def expect(self, wanted):
        held, damaged, leftovers = self.kernel.held()
        self.assertEqual({host: {hop for _, hop in slots} for host, (_, slots) in held.items()}, wanted)
        self.assertEqual((damaged, leftovers), ({}, []))
        self.assertEqual(self.kernel.sync(wanted), [])

    def test_a_join_and_a_leave_edit_the_group_in_place(self):
        self.kernel.sync({V4: {A, B}})
        routes, before = dict(self.kernel.routes), self.kernel.nodes(V4)
        join = self.kernel.sync({V4: {A, B, C}})
        self.expect({V4: {A, B, C}})
        joined = self.kernel.nodes(V4)
        # only the newcomer's slots moved, about a third
        self.assertEqual({new for old, new in zip(before, joined) if old != new}, {C[0]})
        self.assertTrue(60 < len(join) < 110, len(join))
        self.kernel.sync({V4: {A, C}})
        self.expect({V4: {A, C}})
        self.assertEqual({old for old, new in zip(joined, self.kernel.nodes(V4)) if old != new}, {B[0]})
        self.assertEqual(self.kernel.routes, routes)

    def test_every_entry_makes_the_same_table(self):
        """Its own pods are behind a hop of its own, its objects have other
        numbers, and the nodes came in another order."""
        def own(entry, *hops):
            return {V4: {SELF if hop == entry else hop for hop in hops}}

        first, second, outside = Kernel(A[0]), Kernel(B[0]), Kernel()
        first.sync(own(A, A))
        first.sync(own(A, A, B))
        second.sync(own(B, C))
        second.sync({V6: {C}, **own(B, B, C)})
        for hops in [(A, B, C), (B, C), (A, B, C)]:
            first.sync(own(A, *hops))
            second.sync(own(B, *hops))
            outside.sync({V4: set(hops)})
            self.assertEqual(first.nodes(V4), second.nodes(V4))
            self.assertEqual(first.nodes(V4), outside.nodes(V4))

    def test_a_busy_slot_waits_for_a_newcomer(self):
        self.kernel.sync({V4: {A, B}})
        before = self.kernel.nodes(V4)
        self.kernel.busy = set(range(0, keeper.SLOTS, 2))
        self.kernel.sync({V4: {A, B, C}})
        now = self.kernel.nodes(V4)
        self.assertEqual(now[::2], before[::2])
        self.assertIn(C[0], now[1::2])
        self.assertGreater(self.kernel.waiting, 0)
        # and no longer than it has to
        self.kernel.busy = set()
        self.kernel.sync({V4: {A, B, C}})
        self.assertEqual((self.kernel.nodes(V4), self.kernel.waiting), (keeper.spread(frozenset({A[0], B[0], C[0]})), 0))

    def test_a_busy_slot_leaves_a_node_that_left(self):
        self.kernel.sync({V4: {A, B}})
        self.kernel.busy = set(range(keeper.SLOTS))
        self.kernel.sync({V4: {A}})
        self.assertEqual((set(self.kernel.nodes(V4)), self.kernel.waiting), ({A[0]}, 0))

    def test_a_restart_changes_nothing(self):
        wanted = {V4: {A, B}, V6: {A, B}}
        self.kernel.sync(wanted)
        self.assertEqual(self.kernel.sync(wanted), [])

    def test_addresses_do_not_share_hops(self):
        self.kernel.sync({V4: {A, B}, V6: {A, B}})
        self.kernel.sync({V4: {A}, V6: {A, B}})
        self.expect({V4: {A}, V6: {A, B}})

    def test_every_hop_replaced_at_once(self):
        self.kernel.sync({V4: {A, B}})
        self.kernel.sync({V4: {C}})
        self.expect({V4: {C}})

    def test_the_last_hop_takes_the_group_with_it(self):
        self.kernel.sync({V4: {A, B}})
        self.kernel.sync({})
        self.assertEqual((self.kernel.nexthops, self.kernel.routes), ({}, {}))

    def test_a_group_that_lost_slots_with_a_link_is_made_anew(self):
        self.kernel.sync({V4: {SELF, B}})
        for number, hop in list(self.kernel.nexthops.items()):
            if hop == SELF:
                self.kernel.delete(number)
        self.assertIn(V4, self.kernel.held()[1])
        commands = self.kernel.sync({V4: {B}})
        self.expect({V4: {B}})
        # the old group serves until the new one does
        verbs = [command[:2] for command in commands]
        self.assertLess(verbs.index(["route", "replace"]), verbs.index(["nexthop", "del"]))

    def test_a_group_of_an_older_keeper_is_taken_over(self):
        self.kernel.nexthops = {1: A, 2: B, 3: [1, 2]}
        self.kernel.routes = {V4: 3}
        self.kernel.sync({V4: {A, B}})
        self.expect({V4: {A, B}})

    def test_leftovers_of_a_crash_go(self):
        self.kernel.sync({V4: {A}})
        self.kernel.nexthops[keeper.FIRST_ID + 1050] = B
        self.kernel.nexthops[keeper.FIRST_ID + 1051] = [keeper.FIRST_ID + 1050]
        self.kernel.sync({V4: {A}})
        self.expect({V4: {A}})

    def test_only_single_addresses_of_the_pools(self):
        def route(dst, **more):
            return {"dst": dst, "gateway": A[0], "dev": "t0", "flags": [], **more}

        routes = [route("203.0.113.10"), route("203.0.113.0/28"), route("198.51.100.1"), route("default"), route("2001:db8:f::10")]
        self.assertEqual(keeper.wanted_hops(routes, POOLS), {V4: {A}, V6: {A}})

    def test_the_ways_ip_prints_a_next_hop(self):
        via = {"via": {"family": "inet6", "host": A[0]}, "dev": "t0", "flags": ["onlink"]}
        self.assertEqual(keeper.hops_of({"dst": "203.0.113.10", **via}), {A})
        dead = {"gateway": C[0], "dev": "t0", "flags": ["dead", "linkdown"]}
        self.assertEqual(keeper.hops_of({"dst": "x", "nexthops": [via, {"gateway": B[0], "dev": "t0", "flags": []}, dead]}), {A, B})


if __name__ == "__main__":
    unittest.main()
