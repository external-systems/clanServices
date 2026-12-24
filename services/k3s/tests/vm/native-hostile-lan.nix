{lib}:
import ../../../../lib/kube-cluster/tests/vm/native-hostile-lan.nix {
  inherit lib;
  distro = "k3s";
}
