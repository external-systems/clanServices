# nix-unit for an instance that moves the addresses of `ingress`
# (specs/floating-ip.md §11; D216, D219).
{
  module,
  ingressModule,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  number = {
    gate = 10;
    s1 = 11;
    s2 = 12;
    s3 = 13;
  };
  servers = ["s1" "s2" "s3"];
  fixture = {
    _class = "clan.service";
    manifest = {
      name = "cluster";
      description = "Eval fixture: a cluster's and a site's exports";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports.out = ["kube_cluster" "node_transport"];
    };
    roles.member = {
      description = "A machine of the site.";
      interface = {lib, ...}: {
        options.node = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };
      };
      perInstance = {
        machine,
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports ({node_transport.ipv4 = "10.0.0.${toString number.${machine.name}}";}
          // lib.optionalAttrs settings.node {
            kube_cluster = {
              name = "prod";
              members = lib.genAttrs servers (name: {
                ipv4 = "10.0.0.${toString number.${name}}";
                server = true;
              });
            };
          });
      };
    };
  };
  base = {
    site = {
      service = "cluster";
      roles.member.machines = lib.mapAttrs (name: _: {settings.node = name != "gate";}) number;
    };
    front = {
      service = "ingress";
      roles.entry = {
        settings = {
          addresses = {
            ipv4 = ["203.0.113.50"];
            ipv6 = ["2001:db8:f::50" "2001:db8:f::51"];
          };
          certificates.default = "var";
          crowdsec.enable = false;
        };
        machines = {gate = {};} // lib.genAttrs servers (_: {settings.standby = true;});
      };
    };
    mover = {
      service = "floating-ip";
      roles = {
        primary.machines.gate.settings.target = "110";
        candidate = {
          settings.ingress = ["front"];
          machines = lib.genAttrs servers (_: {});
        };
      };
    };
  };
  machinesOf = instances:
    lib.mapAttrs (_: m: m.config)
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      machines = lib.mapAttrs (_: _: {nixpkgs.hostPlatform = "x86_64-linux";}) number;
      modules = {
        cluster = fixture;
        floating-ip = module;
        ingress = ingressModule;
      };
      inventory.instances =
        lib.mapAttrs (_: i: {
          module = {
            name = i.service;
            input = "self";
          };
          inherit (i) roles;
        })
        instances;
    }).config.nixosConfigurations;
  problems = config: builtins.filter (m: lib.hasPrefix "floating-ip" m || lib.hasPrefix "ingress" m) (map (a: a.message) (builtins.filter (a: !a.assertion) config.assertions));
  configs = machinesOf base;
  told = config: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.head config.systemd.services.floating-ip-mover.restartTriggers).text);
  refuses = text: change: {
    expr = lib.any (lib.hasInfix text) (problems (machinesOf (lib.recursiveUpdate base change)).s1);
    expected = true;
  };
in {
  test_clean = {
    expr = lib.concatMap problems (builtins.attrValues configs);
    expected = [];
  };
  test_told = {
    expr = let
      c = told configs.s1;
    in {
      inherit (c) addresses hold release local_health entry_kind;
      primary = removeAttrs c.primary ["votes"];
      votes = builtins.attrValues c.primary.votes;
    };
    expected = {
      # the provider knows the two IPv6 addresses as one /64
      addresses = ["203.0.113.50" "2001:db8:f::50"];
      hold = [["ingress-standby" "serve" "front"]];
      release = [["ingress-standby" "rest" "front"]];
      local_health = [["http://127.0.0.1:18090/ping"]];
      entry_kind = "none";
      primary = {
        name = "gate";
        target = "110";
        health = [["http://10.0.0.10:18090/ping"]];
        quorum = 2;
        down_after = 6;
        return_auto = true;
        return_after = 600;
      };
      votes = ["floating-ip-mover-vote-s1" "floating-ip-mover-vote-s2" "floating-ip-mover-vote-s3"];
    };
  };
  # D216: no token and no mover on the entry machine; its health port is
  # open to the candidates only
  test_primaryHoldsNothing = {
    expr = {
      unit = configs.gate.systemd.services ? floating-ip-mover;
      token = configs.gate.clan.core.vars.generators ? floating-ip-mover-credentials;
      health = lib.hasInfix "ip saddr { 10.0.0.11, 10.0.0.12, 10.0.0.13 } tcp dport 18090 accept" configs.gate.networking.firewall.extraInputRules;
      standby = lib.hasInfix "tcp dport 18090" configs.s1.networking.firewall.extraInputRules;
    };
    expected = {
      unit = false;
      token = false;
      health = true;
      standby = false;
    };
  };
  # the mover is no root: it asks the helper
  test_helper = {
    expr = {
      groups = configs.s1.systemd.services.floating-ip-mover.serviceConfig.SupplementaryGroups;
      socket = configs.s1.systemd.sockets.ingress-standby.socketConfig.SocketGroup;
      onPrimary = configs.gate.systemd.sockets ? ingress-standby;
    };
    expected = {
      groups = ["ingress-standby"];
      socket = "ingress-standby";
      onPrimary = false;
    };
  };
  test_noPrimary = refuses "exactly one machine in the role `primary`" {mover.roles.primary.machines.s3.settings.target = "113";};
  test_primaryWithoutIngress = refuses "is for an instance that moves the addresses of `ingress`" {mover.roles.candidate.settings.ingress = [];};
  test_warmStandby = refuses "is no `standby` of the ingress instance 'front'" {front.roles.entry.machines.s1.settings.standby = false;};
  test_unknownFront = refuses "is no serving entry machine of the ingress instance 'back'" {mover.roles.candidate.settings.ingress = ["back"];};
  test_quorum = refuses "`quorum` is 4" {mover.roles.candidate.settings.quorum = 4;};
  test_otherAddresses = refuses "has other `addresses`" {front.roles.entry.machines.s1.settings.addresses.ipv4 = ["203.0.113.51"];};
  test_noNode = refuses "is no node of a cluster" {site.roles.member.machines = lib.genAttrs servers (_: {settings.node = false;});};
}
