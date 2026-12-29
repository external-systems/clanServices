"""The filter's bookkeeping, with the kernel replaced by dicts."""
import importlib.util
import os
import pathlib
import sys
import tempfile
import unittest

SOURCE = os.environ.get("SOURCE_FILTER", str(pathlib.Path(__file__).parent.parent / "source-filter.py"))
spec = importlib.util.spec_from_file_location("source_filter", SOURCE)
filter_ = importlib.util.module_from_spec(spec)
spec.loader.exec_module(filter_)

CONFIG = {
    "object": "/the/object",
    "links": ["wan"],
    "deny": ["100.64.0.0/10"],
    "guard": {"links": ["vpn"], "destinations": [], "sources": []},
}


def key(index):
    return index.to_bytes(4, sys.byteorder)


class SourceFilter(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.maps = {}
        self.attached = {}
        self.links = {"wan": 2}
        fakes = {
            "PIN": f"{directory.name}/pin",
            "STATE": directory.name,
            "prog_id": lambda path: 7,
            "read_state": lambda: {"object": CONFIG["object"]},
            "bpftool": lambda *args, **kwargs: None,
            "sync_own": lambda: None,
            "index_of": lambda link: self.links.get(link),
            "pinned_links": lambda: list(self.attached),
            "link_info": lambda link: (7, self.attached[link]) if link in self.attached else None,
            "tcx_ingress": lambda: {link: [(7, 1)] for link in self.attached},
            "map_keys": lambda path: self.maps.get(os.path.basename(path), set()),
            "sync_map": self.sync_map,
            "create_link": self.attached.__setitem__,
        }
        for name, fake in fakes.items():
            self.addCleanup(setattr, filter_, name, getattr(filter_, name))
            setattr(filter_, name, fake)

    def sync_map(self, path, wanted, value=None):
        self.maps[os.path.basename(path)] = set(wanted)
        if self.appears and os.path.basename(path) == self.appears:
            self.links["vpn"] = 9
        return 0, 0

    appears = None

    def test_a_link_is_never_attached_without_its_mark(self):
        for moment in ("deny4", "allow4", "gdst4", "admitting", "inside"):
            with self.subTest(moment):
                self.links = {"wan": 2}
                self.attached.clear()
                self.appears = moment
                filter_.apply(CONFIG)
                self.assertEqual("vpn" in self.attached, key(9) in self.maps["inside"])
                self.appears = None
                filter_.apply(CONFIG)
                self.assertEqual(self.attached["vpn"], 9)
                self.assertEqual(self.maps["inside"], {key(9)})
                self.assertEqual(filter_.check(CONFIG), 0)

    def test_the_check_sees_a_missing_mark(self):
        self.links["vpn"] = 9
        filter_.apply(CONFIG)
        self.assertEqual(filter_.check(CONFIG), 0)
        self.maps["inside"] = set()
        self.assertEqual(filter_.check(CONFIG), 1)

    def test_an_outside_link_is_never_marked_inside(self):
        filter_.apply({**CONFIG, "guard": {**CONFIG["guard"], "links": ["wan"]}})
        self.assertEqual(self.maps["inside"], set())


if __name__ == "__main__":
    unittest.main()
