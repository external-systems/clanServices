import importlib.util
import ipaddress
import os
import pathlib
import unittest

SOURCE = os.environ.get("PRIVATE_ROUTES", str(pathlib.Path(__file__).parent.parent / "private-routes.py"))
spec = importlib.util.spec_from_file_location("private_routes", SOURCE)
routes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(routes)

BLOCKS = [ipaddress.ip_network("10.129.0.0/16"), ipaddress.ip_network("fd12:1::/112")]


def service(name, *ips, namespace="default", **meta):
    return {"metadata": {"name": name, "namespace": namespace, **meta}, "status": {"loadBalancer": {"ingress": [{"ip": ip} for ip in ips]}}}


def slice_of(name, *endpoints, namespace="default"):
    return {
        "metadata": {"namespace": namespace, "labels": {routes.NAME: name}},
        "endpoints": [{"nodeName": node, "conditions": {"ready": ready}} for node, ready in endpoints],
    }


class Served(unittest.TestCase):
    def served(self, services, slices):
        return routes.served(services, slices, "alpha", BLOCKS)

    def test_both_families(self):
        found = self.served([service("web", "10.129.0.5", "fd12:1::5")], [slice_of("web", ("beta", True), ("alpha", True))])
        self.assertEqual(found, {"10.129.0.5/32", "fd12:1::5/128"})

    def test_a_pod_elsewhere_or_not_ready_serves_nothing(self):
        for endpoint in [("beta", True), ("alpha", False)]:
            self.assertEqual(self.served([service("web", "10.129.0.5")], [slice_of("web", endpoint)]), set())

    def test_unknown_readiness_counts_as_ready(self):
        self.assertEqual(self.served([service("web", "10.129.0.5")], [slice_of("web", ("alpha", None))]), {"10.129.0.5/32"})

    def test_the_same_name_in_another_namespace(self):
        self.assertEqual(self.served([service("web", "10.129.0.5")], [slice_of("web", ("alpha", True), namespace="other")]), set())

    def test_an_address_outside_the_pool_is_never_announced(self):
        found = self.served([service("web", "192.0.2.1", "10.129.0.5")], [slice_of("web", ("alpha", True))])
        self.assertEqual(found, {"10.129.0.5/32"})

    def test_a_service_without_address_or_going(self):
        slices = [slice_of("web", ("alpha", True))]
        self.assertEqual(self.served([service("web")], slices), set())
        self.assertEqual(self.served([service("web", "10.129.0.5", deletionTimestamp="now")], slices), set())


class Wanted(unittest.TestCase):
    def test_the_routes_of_others_stay(self):
        current = ["10.1.0.0/24", "fd10:1::/64", "10.129.0.9/32", "10.129.0.0/16"]
        self.assertEqual(routes.wanted(current, {"10.129.0.5/32"}, BLOCKS), ["10.1.0.0/24", "10.129.0.5/32", "fd10:1::/64"])


if __name__ == "__main__":
    unittest.main()
