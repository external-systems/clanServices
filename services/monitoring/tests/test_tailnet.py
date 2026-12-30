import json
import pathlib
import sys
import tempfile
import unittest

import tailnet as t


def machine(n, name=None, *tags):
    return {"ipv4": f"100.64.0.{n}", "ipv6": f"fd7a:115c:a1e0::{n}", "name": name, "tags": list(tags)}


class Tailnet(unittest.TestCase):
    def setUp(self):
        self.root = pathlib.Path(tempfile.mkdtemp())
        self.calls = []

    def run_it(self, command, input=None, **_):
        self.calls.append((command, input))

    def answer(self, own, peers):
        (self.root / "query.json").write_text(json.dumps({"self": own, "peers": peers}))

    def found(self, own, peers):
        self.answer(own, peers)
        t.main({"server": [{"query": str(self.root / "query.json"), "file": str(self.root / "out/targets.json"), "tags": ["tag:m-target"]}]})
        return [(e["targets"], e["labels"]["instance"]) for e in json.loads((self.root / "out/targets.json").read_text())]

    def target(self):
        t.main({"target": {"query": str(self.root / "query.json"), "environment": str(self.root / "address.env"), "table": "m", "units": ["a.service"], "nft": "nft", "systemctl": "systemctl"}}, run=self.run_it)

    def test_targets_by_name(self):
        self.assertEqual(self.found(machine(9, "mon", "tag:m-server"), [machine(2, "beta"), machine(1, "alpha")]), [(["100.64.0.1"], "alpha"), (["100.64.0.2"], "beta")])

    def test_the_server_watches_itself_when_it_is_a_target(self):
        self.assertEqual(self.found(machine(9, "mon", "tag:m-target"), []), [(["100.64.0.9"], "mon")])

    def test_a_name_is_a_plain_name(self):
        self.assertEqual(self.found(machine(9), [machine(1, 'x"} evil'), machine(2)]), [(["100.64.0.1"], "100.64.0.1"), (["100.64.0.2"], "100.64.0.2")])

    def test_no_answer_changes_nothing(self):
        self.target()
        t.main({"server": [{"query": str(self.root / "query.json"), "file": str(self.root / "x"), "tags": []}]})
        self.assertEqual(self.calls, [])
        self.assertFalse((self.root / "x").exists())

    def test_a_target_binds_its_address_and_admits_the_server(self):
        self.answer(machine(1), [machine(9)])
        self.target()
        self.assertEqual((self.root / "address.env").read_text(), "TAILNET_IPV4=100.64.0.1\n")
        self.assertEqual([call[0][0] for call in self.calls], ["nft", "systemctl"])
        self.assertIn("add element inet m servers4 { 100.64.0.1, 100.64.0.9 }", self.calls[0][1])
        # a reload of nftables: the sets again, no restart
        self.target()
        self.assertEqual([call[0][0] for call in self.calls], ["nft", "systemctl", "nft"])

    def test_an_address_is_an_address(self):
        self.answer(machine(1), [{**machine(9), "ipv4": "100.64.0.9 } ; flush ruleset"}])
        with self.assertRaises(ValueError):
            self.target()
        self.assertEqual(self.calls, [])

    def test_a_target_learns_where_its_logs_go(self):
        self.answer(machine(1), [machine(9), machine(12)])
        settings = {"target": {"query": str(self.root / "query.json"), "environment": str(self.root / "address.env"), "table": "m", "units": ["a.service"], "logs": True, "nft": "nft", "systemctl": "systemctl"}}
        t.main(settings, run=self.run_it)
        self.assertEqual((self.root / "address.env.logs").read_text(), "LOGS_HOST=100.64.0.9\n")
        self.assertIn("restart", self.calls[-1][0])
        self.calls.clear()
        t.main(settings, run=self.run_it)
        self.assertFalse([command for command, _ in self.calls if "restart" in command])
        # the server is gone from the answer: the old address stays
        self.answer(machine(1), [])
        t.main(settings, run=self.run_it)
        self.assertEqual((self.root / "address.env.logs").read_text(), "LOGS_HOST=100.64.0.9\n")

    def test_only_the_targets_send(self):
        self.answer(machine(9), [machine(1), machine(2)])
        t.main({"senders": {"query": str(self.root / "query.json"), "table": "m-logs", "nft": "nft"}}, run=self.run_it)
        text = self.calls[-1][1]
        self.assertIn("flush set inet m-logs senders4", text)
        self.assertIn("add element inet m-logs senders4 { 100.64.0.1, 100.64.0.2 }", text)
        self.assertNotIn("100.64.0.9", text)

if __name__ == "__main__":
    sys.exit(unittest.main())
