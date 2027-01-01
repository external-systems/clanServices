{
  lib,
  nodes,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/guards.nix {
  inherit lib nodes;
  distro = "k3s";
}
