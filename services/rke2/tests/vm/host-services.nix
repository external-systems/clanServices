{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/host-services.nix {
  inherit lib inputs;
  distro = "rke2";
}
