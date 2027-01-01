{lib}:
import ../../../../lib/kube-cluster/tests/vm/single.nix {
  inherit lib;
  distro = "rke2";
}
