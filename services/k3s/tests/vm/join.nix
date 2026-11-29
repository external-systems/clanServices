# k3s-join: the shared join suite on a netif underlay (the former
# k3s-join-netif folded in, D78; see lib/kube-cluster/tests/vm/join.nix).
{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/join.nix {
  inherit lib inputs;
  distro = "k3s";
  underlay = "netif";
}
