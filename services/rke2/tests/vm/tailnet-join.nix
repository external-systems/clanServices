{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-join.nix {
  inherit lib;
  distro = "rke2";
}
