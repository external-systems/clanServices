{lib}:
import ../../../../lib/kube-cluster/tests/vm/native-lan.nix {
  inherit lib;
  distro = "k3s";
}
