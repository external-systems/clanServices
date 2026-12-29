{lib}:
import ../../../../lib/kube-cluster/tests/vm/tailnet-floating-ip.nix {
  inherit lib;
  distro = "k3s";
}
