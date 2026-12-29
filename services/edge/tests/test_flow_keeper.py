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

CONFIG = {"table": 7400, "pref": 82, "buckets": 512, "idleSeconds": 20, "pools": ["203.0.113.0/24", "2001:db8:f::/64"], "uplinks": ["up0"]}
POOLS = [ipaddress.ip_network(pool) for pool in CONFIG["pools"]]
A, B, C = (("fd7a:115c:a1e0::1", "t0"), ("fd7a:115c:a1e0::2", "t0"), ("fd7a:115c:a1e0::3", "t0"))
V4, V6 = "203.0.113.10/32", "2001:db8:f::10/128"


class Kernel:
    """Nexthop objects and the keeper's table, as `ip -j` prints them."""

    def __init__(self):
        self.nexthops, self.routes = {}, {}

    def do(self, command):
        words = [w for w in command if w not in ("-4", "-6")]
        what, verb = words[0], words[1]
        if what == "route" and verb == "del":
            del self.routes[words[2]]
        elif what == "route":
            self.routes[words[2]] = int(words[words.index("nhid") + 1])
        elif verb == "del":
            self.delete(int(words[3]))
        else:
            number = int(words[3])
            assert (number in self.nexthops) == (verb == "replace"), command
            if "group" in words:
                self.nexthops[number] = [int(i) for i in words[words.index("group") + 1].split("/")]
            else:
                self.nexthops[number] = (words[words.index("via") + 1], words[words.index("dev") + 1])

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
        held, leftovers = self.held()
        commands = keeper.plan(wanted, held, leftovers, CONFIG)
        for command in commands:
            self.do(command)
        return commands


class FlowKeeper(unittest.TestCase):
    def setUp(self):
        self.kernel = Kernel()

    def expect(self, wanted):
        held, leftovers = self.kernel.held()
        self.assertEqual({host: set(members) for host, (_, members) in held.items()}, wanted)
        self.assertEqual(leftovers, [])
        self.assertEqual(self.kernel.sync(wanted), [])

    def test_a_join_and_a_leave_edit_the_group_in_place(self):
        self.kernel.sync({V4: {A, B}})
        before = dict(self.kernel.routes)
        self.kernel.sync({V4: {A, B, C}})
        self.expect({V4: {A, B, C}})
        leave = self.kernel.sync({V4: {A, C}})
        self.expect({V4: {A, C}})
        self.assertEqual(self.kernel.routes, before)
        # the hop that left is deleted, and the group is not written again
        self.assertEqual([c[:2] for c in leave], [["nexthop", "del"]])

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

    def test_leftovers_of_a_crash_go(self):
        self.kernel.sync({V4: {A}})
        self.kernel.nexthops[keeper.FIRST_ID + 50] = B
        self.kernel.nexthops[keeper.FIRST_ID + 51] = [keeper.FIRST_ID + 50]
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
