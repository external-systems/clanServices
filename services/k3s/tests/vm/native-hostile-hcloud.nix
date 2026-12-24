{lib}:
import ../../../../lib/kube-cluster/tests/vm/native-hostile-hcloud.nix {
  inherit lib;
  distro = "k3s";
}
