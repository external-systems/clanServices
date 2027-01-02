{lib, ...}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-tuned.nix {
  inherit lib;
  distro = "k3s";
}
