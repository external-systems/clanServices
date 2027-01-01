import importlib.util
import json
import os
import tempfile
import types
import unittest

spec = importlib.util.spec_from_file_location("names", os.environ["NAMES"])
n = importlib.util.module_from_spec(spec)
spec.loader.exec_module(n)


def node(name, last, tags=("tag:c-server",), connected=True, **more):
    return {"name": name, "addresses": [f"100.64.0.{last}", f"fd7a:115c:a1e0::{last}"], "owner": {"user": None, "tags": list(tags)}, "connectedToControl": connected, **more}


MACHINES = [{"name": "a", "tags": ["tag:c-server"]}, {"name": "b", "tags": ["tag:c-server"]}]


class Names(unittest.TestCase):
    def last(self, nodes, current=()):
        found = n.choose(MACHINES, nodes, current)
        return int(found[0].rsplit(".", 1)[1]) if found else None

    def test_the_first_connected(self):
        self.assertEqual(self.last([node("b", 2), node("a", 1)]), 1)
        self.assertEqual(self.last([node("b", 2), node("a", 1, connected=False)]), 2)

    def test_it_stays_while_it_is_connected(self):
        two = ["fd7a:115c:a1e0::2", "100.64.0.2"]
        self.assertEqual(self.last([node("b", 2), node("a", 1)], two), 2)
        self.assertEqual(self.last([node("b", 2, connected=False), node("a", 1)], two), 1)
        # Headscale itself has just started
        self.assertEqual(self.last([node("b", 2, connected=False), node("a", 1, connected=False)], two), 2)

    def test_a_name_alone_is_not_believed(self):
        self.assertIsNone(self.last([node("a", 9, tags=()), node("b", 8, tags=("tag:other",))]))
        self.assertIsNone(self.last([{**node("a", 9), "owner": {"user": {"name": "dan"}, "tags": None}}]))
        self.assertIsNone(self.last([node("a", 1, expired=True)]))

    def test_step(self):
        with tempfile.TemporaryDirectory() as where:
            static = {"name": "x.tail.test", "type": "A", "value": "10.0.0.1"}
            config = {"headscale": "headscale", "file": where + "/records.json", "records": [static], "names": {"api.tail.test": MACHINES}}

            def run(nodes, code=0):
                return lambda *_, **__: types.SimpleNamespace(returncode=code, stdout=json.dumps(nodes))

            n.step(config, run([node("a", 1)]))
            self.assertEqual([(r["type"], r["value"]) for r in n.read(config["file"])], [("A", "10.0.0.1"), ("A", "100.64.0.1"), ("AAAA", "fd7a:115c:a1e0::1")])
            stamp = os.stat(config["file"]).st_mtime_ns
            n.step(config, run([node("a", 1)]))
            n.step(config, run([], code=1))
            self.assertEqual(os.stat(config["file"]).st_mtime_ns, stamp)
            # no node at all: the static record alone
            n.step(config, run(None))
            self.assertEqual(n.read(config["file"]), [static])


if __name__ == "__main__":
    unittest.main()
