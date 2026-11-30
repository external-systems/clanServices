# THROWAWAY review probe (FAB-7, FAB-8): eval only, never booted. The
# `routed-fabric` suite (netif underlay 192.168.1.0/24) plus an
# `extraPrefixes` default route and a fabric origin that is the underlay
# network of every member (and holds every deploy target).
{...}: {
  imports = [./default.nix];

  clan = {
    inventory.instances = {
      fleet.roles.leaf.machines.alpha.settings.adjacencies.spine-a.extraPrefixes = ["0.0.0.0/0" "::/0"];
      zones = {
        module.name = "zone-fixture";
        module.input = "self";
        roles.default.machines.beta = {};
      };
    };
    modules.zone-fixture = {
      _class = "clan.service";
      manifest = {
        name = "zone-fixture";
        description = "A fabric origin that overlaps the underlay";
        readme = "Publishes fabric_origin for the probe.";
        exports.out = ["fabric_origin"];
      };
      roles.default = {
        description = "Publish the network";
        perInstance = {mkExports, ...}: {
          exports = mkExports {fabric_origin.prefixes = ["192.168.1.0/24"];};
        };
      };
    };
  };
}
