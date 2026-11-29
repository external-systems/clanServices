# rke2-join: the shared join suite on a netif underlay (the former
# rke2-join-netif folded in, D78; see lib/kube-cluster/tests/vm/join.nix).
{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/join.nix {
  inherit lib inputs;
  distro = "rke2";
  underlay = "netif";
}
