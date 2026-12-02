# k3s-cilium-upgrade: a Cilium patch upgrade under load, one node at a
# time (see lib/kube-cluster/tests/vm/upgrade.nix).
{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/upgrade.nix {
  inherit lib inputs;
  distro = "k3s";
}
