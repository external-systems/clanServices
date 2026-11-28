# rke2-cis: the join cluster (one server, one agent on the routed fabric)
# with `profile = "cis"` (SPEC.md D78): the profile is in force, and Pod
# Security, pods across nodes, cluster DNS, kube-system and the audit log
# work under it.
{
  lib,
  inputs,
  ...
}:
import ../../../../lib/kube-cluster/tests/vm/join.nix {
  inherit lib inputs;
  distro = "rke2";
  profile = "cis";
}
