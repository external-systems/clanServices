{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-elastic.nix {
  inherit lib;
  distro = "k3s";
}
