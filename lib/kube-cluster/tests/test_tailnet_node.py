import importlib.util
import json
import os
import pathlib
import tempfile
import unittest

SOURCE = os.environ.get("TAILNET_NODE", str(pathlib.Path(__file__).parent.parent / "tailnet-node.py"))
spec = importlib.util.spec_from_file_location("tailnet_node", SOURCE)
node = importlib.util.module_from_spec(spec)
spec.loader.exec_module(node)


def machine(n):
    return {"ipv4": f"100.64.0.{n}", "ipv6": f"fd7a:115c:a1e0::{n}"}


class TailnetNode(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.root = pathlib.Path(self.dir.name)
        self.calls = []
        (self.root / "template").write_text("backend api\n@SERVERS_api@\n")

    def settings(self, is_server=False):
        return {
            "queries": {name: str(self.root / f"{name}.json") for name in ("servers", "members", "scrapers", "people")},
            "isServer": is_server,
            "table": "kube-test",
            "nft": "nft",
            "systemctl": "systemctl",
            "haproxyReload": "k3s-test-haproxy.service",
            "distroConfig": str(self.root / "etc/50-node-ip.yaml"),
            "haproxyTemplate": str(self.root / "template"),
            "haproxyConfig": str(self.root / "haproxy.cfg"),
            "ports": {"api": 6443},
        }

    def answer(self, name, own, peers):
        (self.root / f"{name}.json").write_text(json.dumps({"self": own, "peers": peers}))

    def run_node(self, **options):
        self.calls = []
        return node.main(self.settings(**options), run=lambda command, **kwargs: self.calls.append((command, kwargs.get("input"))))

    def test_worker(self):
        self.answer("servers", machine(9), [machine(2), machine(1)])
        self.answer("members", machine(9), [machine(1), machine(2), machine(8)])
        self.run_node()
        config = json.loads((self.root / "etc/50-node-ip.yaml").read_text())
        self.assertEqual(config, {"node-ip": "100.64.0.9,fd7a:115c:a1e0::9", "kubelet-arg+": ["node-ip=100.64.0.9,fd7a:115c:a1e0::9"]})
        proxy = (self.root / "haproxy.cfg").read_text()
        self.assertEqual(proxy.count("server s"), 4)
        self.assertNotIn("backup", proxy)
        self.assertNotIn("100.64.0.8", proxy)
        self.assertLess(proxy.index("100.64.0.1:"), proxy.index("100.64.0.2:"))

    def test_server_uses_itself_first(self):
        self.answer("servers", machine(1), [machine(2)])
        self.answer("members", machine(1), [machine(2)])
        self.run_node(is_server=True)
        lines = [line for line in (self.root / "haproxy.cfg").read_text().splitlines() if "server s" in line]
        self.assertEqual([line.endswith("backup") for line in lines], [False, False, True, True])
        config = json.loads((self.root / "etc/50-node-ip.yaml").read_text())
        self.assertEqual(config["tls-san+"], ["100.64.0.1", "fd7a:115c:a1e0::1"])

    def test_first_server_stands_alone(self):
        self.answer("servers", machine(1), [])
        self.answer("members", machine(1), [])
        self.run_node(is_server=True)
        self.assertIn("100.64.0.1:6443", (self.root / "haproxy.cfg").read_text())

    def test_same_answer_reloads_nothing_but_fills_the_sets(self):
        self.answer("servers", machine(9), [machine(1)])
        self.answer("members", machine(9), [machine(1)])
        self.run_node()
        self.assertEqual([call[0][0] for call in self.calls], ["nft", "systemctl"])
        self.run_node()
        self.assertEqual([call[0][0] for call in self.calls], ["nft"])

    def test_guard_classes(self):
        self.answer("servers", machine(9), [machine(1)])
        self.answer("members", machine(9), [machine(1), machine(8)])
        self.run_node()
        rules = self.calls[0][1]
        self.assertIn("flush set inet kube-test servers4\nadd element inet kube-test servers4 { 100.64.0.1, 100.64.0.9 }", rules)
        self.assertIn("members6 { fd7a:115c:a1e0::1, fd7a:115c:a1e0::8, fd7a:115c:a1e0::9 }", rules)

    def test_scrapers_come_when_they_come(self):
        self.answer("servers", machine(9), [machine(1)])
        self.answer("members", machine(9), [machine(1)])
        self.run_node()
        self.assertNotIn("scrapers", self.calls[0][1])
        self.answer("scrapers", machine(9), [machine(5)])
        self.run_node()
        self.assertIn("scrapers4 { 100.64.0.5, 100.64.0.9 }", self.calls[-1][1])

    def test_people_come_and_go(self):
        for name in ("servers", "members"):
            self.answer(name, machine(9), [machine(1)])
        for peers, elements in [([machine(6)], "100.64.0.6, 100.64.0.9"), ([], "100.64.0.9")]:
            self.answer("people", machine(9), peers)
            self.run_node(is_server=True)
            self.assertIn(f"people4 {{ {elements} }}", self.calls[0][1])
            self.calls.clear()

    def test_incomplete_answer_changes_nothing(self):
        self.answer("servers", machine(9), [machine(1)])
        self.assertEqual(self.run_node(), 0)
        self.assertEqual(self.calls, [])
        self.assertFalse((self.root / "haproxy.cfg").exists())

    def test_an_address_is_an_address(self):
        self.answer("servers", machine(9), [{"ipv4": "100.64.0.1 } ; flush ruleset", "ipv6": "fd7a:115c:a1e0::1"}])
        self.answer("members", machine(9), [])
        with self.assertRaises(ValueError):
            self.run_node()
        self.assertEqual(self.calls, [])


if __name__ == "__main__":
    unittest.main()
