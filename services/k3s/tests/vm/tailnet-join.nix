{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-join.nix {
  inherit lib;
  distro = "k3s";
}
