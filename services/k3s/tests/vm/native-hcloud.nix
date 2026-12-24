{lib}:
import ../../../../lib/kube-cluster/tests/vm/native-hcloud.nix {
  inherit lib;
  distro = "k3s";
}
