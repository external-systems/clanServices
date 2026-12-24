{lib}:
import ../../../../lib/kube-cluster/tests/vm/site-gateway.nix {
  inherit lib;
  distro = "k3s";
}
