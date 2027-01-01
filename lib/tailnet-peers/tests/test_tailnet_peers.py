import json
import os
import stat
import tempfile
import unittest

import tailnet_peers as t


def node(n, *tags):
    return {"TailscaleIPs": [f"100.64.0.{n}", f"fd7a:115c:a1e0::{n}"], "Tags": list(tags) or None}


def status(*peers, state="Running"):
    return {"BackendState": state, "Self": node(1, "tag:c-worker"), "Peer": {str(i): p for i, p in enumerate(peers)}}


def ends(value):
    return [int(p["ipv4"].rsplit(".", 1)[1]) for p in value["peers"]]


class Answer(unittest.TestCase):
    def test_by_tag_only_and_sorted(self):
        found = t.answer(status(node(4, "tag:c-server"), node(3, "tag:d-server"), node(2, "tag:x", "tag:c-server"), node(5)), ["tag:c-server"])
        self.assertEqual(ends(found), [2, 4])
        self.assertEqual(found["self"], {"ipv4": "100.64.0.1", "ipv6": "fd7a:115c:a1e0::1"})

    def test_details(self):
        peer = {**node(2, "tag:b", "tag:a"), "DNSName": "beta.tail.test."}
        found = t.answer(status(peer, node(3, "tag:a")), ["tag:a"], details=True)
        self.assertEqual([(p["name"], p["tags"]) for p in found["peers"]], [("beta", ["tag:a", "tag:b"]), (None, ["tag:a"])])
        self.assertEqual(found["self"]["tags"], ["tag:c-worker"])

    def test_nothing_known(self):
        for state in ["NeedsLogin", "Stopped", "NoState", "Starting"]:
            self.assertIsNone(t.answer(status(node(2, "tag:a"), state=state), ["tag:a"]))
        self.assertIsNone(t.answer({"BackendState": "Running", "Self": {"TailscaleIPs": None}, "Peer": None}, ["tag:a"]))

    def test_the_last_peers_stand(self):
        two, one, none = (t.answer(status(*peers), ["tag:a"]) for peers in [(node(2, "tag:a"), node(3, "tag:a")), (node(3, "tag:a"),), ()])
        self.assertEqual(ends(t.merge(None, two)), [2, 3])
        self.assertEqual(ends(t.merge(none, two)), [2, 3])
        self.assertEqual(ends(t.merge(one, two)), [3])
        self.assertEqual(ends(t.merge(none, None)), [])
        self.assertIsNone(t.merge(None, None))


class Users(unittest.TestCase):
    def status(self, *peers):
        return {**status(*peers), "User": {"1": {"LoginName": "ann"}, "2": {"LoginName": "dan"}, "3": {"LoginName": "tagged-devices"}}}

    def test_by_owner_and_never_with_a_tag(self):
        found = self.status({**node(2), "UserID": 1}, {**node(3), "UserID": 2}, {**node(4, "tag:x"), "UserID": 1}, {**node(5), "UserID": 9}, node(6))
        self.assertEqual(ends(t.answer(found, [], users=["ann"])), [2])
        self.assertEqual(ends(t.answer(found, ["tag:x"], users=["ann", "dan"])), [2, 3, 4])
        self.assertEqual(ends(t.answer(found, [])), [])

    def test_the_last_person_leaves(self):
        old = t.answer(self.status({**node(2), "UserID": 1}), [], users=["ann"])
        new = t.answer(self.status(), [], users=["ann"])
        self.assertEqual(ends(t.merge(new, old, keep=False)), [])
        self.assertEqual(ends(t.merge(None, old, keep=False)), [2])


class Run(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.command = os.path.join(self.dir, "run")
        self.config = {"runtime": self.dir + "/run.d", "state": self.dir + "/state", "retry": 0}
        for name in ["runtime", "state"]:
            os.mkdir(self.config[name])
        self.does(0)

    def does(self, code):
        with open(self.command, "w") as file:
            file.write(f"#!/bin/sh\ncat \"$1\" >> {self.dir}/log\necho >> {self.dir}/calls\nexit {code}\n")
        os.chmod(self.command, stat.S_IRWXU)

    def calls(self):
        try:
            with open(self.dir + "/calls") as file:
                return len(file.readlines())
        except FileNotFoundError:
            return 0

    def query(self):
        return t.Query("q", {"tags": ["tag:a"], "run": self.command}, self.config)

    def test_runs_on_a_change_only(self):
        query = self.query()
        self.assertFalse(query.settled())
        for peers, calls in [((node(2, "tag:a"),), 1), ((node(2, "tag:a"),), 1), ((node(2, "tag:a"), node(9)), 1), ((), 1), ((node(3, "tag:a"),), 2)]:
            query.update(status(*peers))
            query.act()
            self.assertEqual(self.calls(), calls)
        self.assertTrue(query.settled())

    def test_retries_until_it_succeeds(self):
        self.does(1)
        query = self.query()
        query.update(status(node(2, "tag:a")))
        query.act()
        query.act()
        self.assertEqual(self.calls(), 2)
        self.assertFalse(query.settled())
        self.does(0)
        query.act()
        query.act()
        self.assertEqual(self.calls(), 3)
        self.assertTrue(query.settled())

    def test_nothing_waits_for_an_optional_query(self):
        self.does(1)
        optional = t.Query("o", {"tags": ["tag:a"], "run": self.command, "required": False}, self.config)
        needed = t.Query("n", {"tags": ["tag:a"], "run": None}, self.config)
        for query in (optional, needed):
            self.assertFalse(t.settled([optional, needed]))
            query.update(status(node(2, "tag:a")))
            query.act()
        self.assertFalse(optional.settled())
        self.assertTrue(t.settled([optional, needed]))
        # it is still owed, and tried again
        self.assertIsNotNone(optional.act())

    def test_starts_from_the_saved_peers(self):
        first = self.query()
        first.update(status(node(2, "tag:a")))
        second = self.query()
        second.update(None)
        second.act()
        self.assertTrue(second.settled())
        with open(second.file) as file:
            self.assertEqual(ends(json.load(file)), [2])

    def test_a_broken_saved_file_is_no_answer(self):
        with open(self.config["state"] + "/q.json", "w") as file:
            file.write("{")
        query = self.query()
        query.update(None)
        self.assertFalse(query.settled())


if __name__ == "__main__":
    unittest.main()
