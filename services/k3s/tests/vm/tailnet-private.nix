{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-private.nix {
  inherit lib;
  distro = "k3s";
}
