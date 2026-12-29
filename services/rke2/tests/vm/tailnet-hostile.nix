{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-hostile.nix {
  inherit lib;
  distro = "rke2";
}
