{
  lib,
  nodes,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-l7.nix {
  inherit lib nodes;
  distro = "rke2";
}
