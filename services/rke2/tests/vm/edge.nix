{
  lib,
  inputs,
  nodes,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/edge.nix {
  inherit lib inputs nodes;
  distro = "rke2";
}
