# <distro>-v6only (SPEC.md D67): the join cluster (one server, one agent
# on the routed fabric, lib/kube-cluster/tests/vm/join.nix) on machines
# whose only NIC address is IPv6, declared through the netif service.
# Node addresses stay the dual-stack fabric addresses; the WireGuard
# endpoints are the IPv6 underlay addresses. The former <distro>-join was
# folded in (2026-12-05 review, item 18): the join body runs here whole,
# its netif phases (N14, N17, N6) and the two machine classes (DP-K19)
# included. One more phase pins that no NIC has an IPv4 address and that
# the fabric runs over IPv6 endpoints.
{
  lib,
  inputs,
  distro,
}: let
  body = import ../../../kube-cluster/tests/vm/join.nix {
    inherit lib inputs distro;
    underlay = "netif";
    v6only = true;
    nodeClasses = true;
  };
  joinMarker = "print(\"${lib.toUpper distro}_JOIN_OK\")";
in
  body
  // {
    name = "${distro}-v6only";

    # The phase is spliced in after the join body's marker, which stays
    # as an intermediate marker. Fail the evaluation when that marker is
    # gone: a miss would drop the phase and leave the suite green.
    testScript = assert lib.hasInfix joinMarker body.testScript;
      builtins.replaceStrings
      [joinMarker]
      [
        (lib.concatStringsSep "\n    " [
          joinMarker
          "with subtest(\"no NIC has an IPv4 address; the fabric runs over IPv6 endpoints (D67)\"):"
          "    for node in [alpha, beta]:"
          "        ipv4 = node.succeed(\"ip -4 -o addr show dev eth1\").strip()"
          "        assert ipv4 == \"\", f\"{node.name}: the NIC has an IPv4 address: {ipv4}\""
          "        endpoints = [line.split()[-1] for line in node.succeed(\"wg show all endpoints\").strip().splitlines()]"
          "        assert endpoints and all(endpoint.startswith(\"[2001:db8:1::\") for endpoint in endpoints), f\"{node.name}: {endpoints}\""
          "print(\"${lib.toUpper distro}_V6ONLY_OK\")"
        ])
      ]
      body.testScript;
  }
