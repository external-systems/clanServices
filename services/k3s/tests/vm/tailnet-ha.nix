{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-ha.nix {
  inherit lib;
  distro = "k3s";
}
