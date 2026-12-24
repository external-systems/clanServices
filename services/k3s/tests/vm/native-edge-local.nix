{lib}:
import ../../../../lib/kube-cluster/tests/vm/native-edge.nix {
  inherit lib;
  distro = "k3s";
  kind = "local";
}
