{lib}:
import ../../../../lib/kube-cluster/tests/vm/decider.nix {
  inherit lib;
  distro = "rke2";
}
