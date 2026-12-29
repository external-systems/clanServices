{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-entry-node.nix {
  inherit lib;
  distro = "k3s";
}
