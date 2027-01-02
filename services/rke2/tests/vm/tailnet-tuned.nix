{lib, ...}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-tuned.nix {
  inherit lib;
  distro = "rke2";
}
