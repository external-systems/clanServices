{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-entry-hostile.nix {
  inherit lib;
  distro = "k3s";
}
