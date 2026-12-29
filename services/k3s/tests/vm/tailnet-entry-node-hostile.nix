{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-entry-node-hostile.nix {
  inherit lib;
  distro = "k3s";
}
