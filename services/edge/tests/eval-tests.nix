{
  module,
  headscaleModule,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machines = lib.genAttrs ["b1" "b2" "n3"] (_: {
    nixpkgs.hostPlatform = "x86_64-linux";
  });
  blocks = ["203.0.113.10/32" "2001:db8:f::10/128"];
  baseInventory.instances = {
    net = {
      module.name = "headscale";
      module.input = "self";
      roles.client = {
        settings.loginServer = "https://hs.test";
        machines = lib.genAttrs ["b1" "b2" "n3"] (_: {});
      };
    };
    prod = {
      module.name = "cluster-exports";
      module.input = "self";
      roles.server = {
        settings.pools = {
          web = {
            inherit blocks;
            public = true;
          };
          inside.blocks = ["172.16.1.0/24"];
        };
        machines.n3 = {};
      };
    };
    edge = {
      module.name = "edge";
      module.input = "self";
      roles.entry = {
        settings = {
          cluster = "prod";
          uplink = "eth0";
        };
        machines = {
          b1 = {};
          b2 = {};
        };
      };
    };
  };
  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces inventory machines;
      modules = {
        edge = module;
        headscale = headscaleModule;
        cluster-exports = import ../../../tests/cluster-exports.nix;
      };
    };
  configsOf = inventory: lib.mapAttrs (_: machine: machine.config) (mkEvaled inventory).config.nixosConfigurations;
  base = configsOf baseInventory;
  with' = patch: configsOf (lib.recursiveUpdate baseInventory patch);
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  exported = builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "edge" && scope.machineName == "b1") (mkEvaled baseInventory).config.exports));
  fleet = import ../../../lib/kube-cluster/fleet-checks.nix {inherit lib;};
in {
  # One whole configuration evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [base.b1 base.b2];

  # What the kube services and `floating-ip` read: the cluster's public
  # pools and no other, which may be on any of the instance's entries.
  test_export = {
    expr = {
      inherit (exported.edge) cluster uplink entries;
      inherit (exported.tailnet) tags;
      grants = builtins.length exported.tailnet.grants > 0;
    };
    expected = {
      cluster = "prod";
      uplink = "eth0";
      entries.prod = {
        addresses = blocks;
        kind = "floating";
        candidates = ["b1" "b2"];
      };
      tags = ["tag:prod-entry"];
      grants = true;
    };
  };

  # The machine's part, which lib/public-entry renders; a machine without
  # the role has none.
  test_entry = {
    expr = {
      entry = {inherit (base.b1.clanServices.publicEntry) name entry pools uplink nodeTags;};
      other = (base.n3.clanServices or {}) ? publicEntry;
    };
    expected = {
      entry = {
        name = "prod";
        entry = true;
        pools = blocks;
        uplink = "eth0";
        nodeTags = ["tag:prod-server" "tag:prod-worker"];
      };
      other = false;
    };
  };

  # The eval errors.
  test_assertions = {
    expr = {
      noCluster = failedAssertion (with' {instances.edge.roles.entry.settings.cluster = "other";}).b1 "there is no cluster 'other'";
      noPublicPool = failedAssertion (with' {instances.prod.roles.server.settings.pools.web.public = false;}).b1 "has no pool with 'public = true'";
      clean = failedAssertion base.b1 "edge/";
    };
    expected = {
      noCluster = true;
      noPublicPool = true;
      clean = false;
    };
  };

  # R16 (the fleet check `edge-entry-public-pool`): a cluster with a
  # public pool has an entry that names it.
  test_fleetPublicPool = let
    check = exports: (fleet.mkFleetChecks clanLib exports).edge-entry-public-pool;
    cluster = public: {
      "k3s:c1:server:b1".kube_cluster = {
        schemaVersion = 1;
        name = "c1";
        pools.web = {
          blocks = ["203.0.113.16/28"];
          inherit public;
        };
      };
    };
    entry = name: {
      "edge:e1:entry:b1".edge = {
        schemaVersion = 1;
        cluster = name;
      };
    };
    lonely = check (cluster true);
  in {
    expr = {
      named = (check (cluster true // entry "c1")).assertion;
      lonely = lonely.assertion;
      message = lib.hasInfix "k3s/c1" lonely.message;
      ofAnother = (check (cluster true // entry "c2")).assertion;
      private = (check (cluster false)).assertion;
    };
    expected = {
      named = true;
      lonely = false;
      message = true;
      ofAnother = false;
      private = true;
    };
  };
}
