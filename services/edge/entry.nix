# The role `entry` of `edge`.
{
  clanLib,
  lib,
  instanceName,
  settings,
  machine,
  exports,
  mkExports,
  roles,
  ...
}: let
  publicEntry = import ../../lib/public-entry {inherit lib;};
  inherit (settings) cluster;
  ofCluster = lib.attrValues (clanLib.selectExports (scope: scope.instanceName == cluster) exports);
  clusters = builtins.filter (value: value != null) (map (value: value.kube_cluster or null) ofCluster);
  kubeCluster =
    if clusters == []
    then null
    else builtins.head clusters;
  pools =
    if kubeCluster == null
    then []
    else lib.concatMap (pool: lib.optionals pool.public pool.blocks) (lib.attrValues kubeCluster.pools);
  nodeTags = ["tag:${cluster}-server" "tag:${cluster}-worker"];
  entryTag = publicEntry.tag cluster;
  tailnets = builtins.filter (network: network != null) (map (value: value.private_network or null) (
    lib.attrValues (clanLib.selectExports (scope: scope.machineName == machine.name) exports)
  ));
in {
  exports = mkExports {
    edge = {
      schemaVersion = 1;
      inherit cluster;
      # of a node of the cluster: no Cilium device (lib/kube-cluster/devices.nix)
      inherit (settings) uplink;
      # for `floating-ip`: the pools move together
      entries.${cluster} = {
        addresses = pools;
        kind = "floating";
        candidates = builtins.attrNames roles.entry.machines;
      };
    };
    tailnet = {
      tags = [entryTag];
      grants = publicEntry.grants {inherit nodeTags entryTag;};
    };
  };
  nixosModule = {
    imports = [../../lib/public-entry/nixos.nix];
    assertions = [
      {
        assertion = kubeCluster != null;
        message = "edge/${instanceName}: there is no cluster '${cluster}'. Name its instance in 'cluster'";
      }
      {
        assertion = kubeCluster == null || pools != [];
        message = "edge/${instanceName}: the cluster '${cluster}' has no pool with 'public = true', so there is no address to serve";
      }
    ];
    clanServices.publicEntry = {
      name = cluster;
      entry = true;
      inherit pools nodeTags;
      inherit (settings) uplink;
      tailnetMtu = lib.mkIf (tailnets != []) (builtins.head tailnets).mtu;
    };
  };
}
