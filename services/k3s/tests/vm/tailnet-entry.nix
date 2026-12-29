{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-entry.nix {
  inherit lib;
  distro = "k3s";
}
