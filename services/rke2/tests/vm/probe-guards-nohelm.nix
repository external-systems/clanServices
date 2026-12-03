{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/ha.nix {
  inherit lib inputs;
  distro = "rke2";
  part = "guards";
  probeName = "probe-guards-rke2-nohelm";
  # every chart rke2 1.37.1 still installed in run W 2 (W1.charts,
  # W1.manifests)
  probeConfig.disable = [
    "rke2-gateway-api-crd"
    "rke2-runtimeclasses"
    "rke2-security-responder"
    "rke2-snapshot-controller-crd"
    "rke2-traefik"
    "rke2-traefik-crd"
  ];
}
