{
  lib,
  nodes,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/guards.nix {
  inherit lib nodes;
  distro = "rke2";
}
