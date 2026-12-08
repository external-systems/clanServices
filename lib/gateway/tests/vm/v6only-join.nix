# <distro>-v6only (SPEC.md D67): the join cluster (one server, one agent
# on the routed fabric) on machines whose only NIC address is IPv6,
# declared through the netif service. Node addresses stay the dual-stack
# fabric addresses; the WireGuard endpoints are the IPv6 underlay
# addresses. The body is lib/kube-cluster/tests/vm/join.nix: it holds
# every phase, the former <distro>-join (review 2026-12-05, item 18),
# rke2-cis and k3s-frr-failure (review 2026-12-08, owner's answer 7)
# included.
{
  lib,
  inputs,
  distro,
}:
import ../../../kube-cluster/tests/vm/join.nix {inherit lib inputs distro;}
