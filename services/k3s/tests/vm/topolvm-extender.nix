{
  lib,
  nodes,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/topolvm.nix {
  inherit lib nodes;
  distro = "k3s";
  scoring = "extender";
}
