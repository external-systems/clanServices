{
  module,
  edgeModule,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  machineConfigs = lib.genAttrs ["b1" "b2" "n3"] (_: {
    nixpkgs.hostPlatform = "x86_64-linux";
    services.openssh.enable = true;
  });
  baseInventory.instances = {
    edge = {
      module.name = "edge";
      module.input = "self";
      roles.border = {
        settings = {
          uplink = "uplink";
          gateway4 = "203.0.113.1";
          entries.web = {
            kind = "floating";
            addresses = ["198.51.100.10/32"];
          };
        };
        machines.b1.settings.entries.fixed.addresses = ["198.51.100.32/28"];
        machines.b2 = {};
      };
      roles.backend.machines.n3.settings.endpoint = "192.0.2.3";
    };
    # the backend is a fabric member (its ASN)
    fabric = {
      module.name = "fake-transport";
      module.input = "self";
      roles.node.machines.n3.settings = {
        ipv4 = "10.9.0.3";
        ipv6 = "fd09::3";
        asn = 4200000003;
      };
    };
    web-ip = {
      module.name = "floating-ip";
      module.input = "self";
      roles.candidate = {
        settings = {
          entry = "web";
          addresses = ["198.51.100.10"];
        };
        machines.b1.settings.target = "101";
        machines.b2.settings.target = "102";
      };
    };
  };
  mkEvaled = inventory:
    clanLib.clan {
      self = {};
      # the edge fixture holds the borders' public keys
      directory = ../../edge/tests/fixtures;
      inherit exportInterfaces inventory;
      machines = machineConfigs;
      modules = {
        edge = edgeModule;
        floating-ip = module;
        fake-transport = import ../../../tests/fake-transport.nix;
      };
    };
  configsOf = inventory: lib.mapAttrs (_: machine: machine.config) (mkEvaled inventory).config.nixosConfigurations;
  base = configsOf baseInventory;
  with' = patch: configsOf (lib.recursiveUpdate baseInventory patch);
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  unit = config: config.systemd.services.floating-ip-web-ip;
  exported = builtins.head (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "floating-ip" && scope.machineName == "b1") (mkEvaled baseInventory).config.exports));
in {
  # One whole configuration evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [base.b1 base.b2];

  # DP-K22: a decider per candidate; the provider's credentials are a
  # clan var handed over as files, never an argument.
  test_decider = {
    expr = {
      b1 = (unit base.b1).serviceConfig.Restart;
      # D292: the node's identity is there first
      afterKube = lib.elem "rke2-server.service" (unit base.b1).after;
      notOnBackend = base.n3.systemd.services ? floating-ip-web-ip;
      credentials = map (entry: builtins.head (lib.splitString ":" entry)) (unit base.b1).serviceConfig.LoadCredential;
      identity = lib.elem "kube-key:/var/lib/rancher/rke2/agent/client-kubelet.key" (unit base.b1).serviceConfig.LoadCredential;
      generator = base.b1.clan.core.vars.generators ? floating-ip-web-ip-credentials;
      shared = base.b1.clan.core.vars.generators.floating-ip-web-ip-credentials.share;
      robot = builtins.filter (name: !(lib.hasPrefix "kube" name)) (map (entry: builtins.head (lib.splitString ":" entry)) (unit (with' {instances.web-ip.roles.candidate.settings.provider.kind = "hrobot";}).b1).serviceConfig.LoadCredential);
      # a deploy that moves the entry's anchor restarts the decider (it
      # holds the new anchor); one that changes nothing does not
      anchorRestarts = toString (unit base.b1).restartTriggers != toString (unit (with' {instances.edge.roles.border.settings.entries.web.slot = 9;}).b1).restartTriggers;
      sameStays = toString (unit base.b1).restartTriggers == toString (unit (with' {instances.edge.roles.border.machines.b2.settings.gateway6 = null;}).b1).restartTriggers;
    };
    expected = {
      b1 = "always";
      afterKube = true;
      notOnBackend = false;
      # the node's identity (rke2 here) and the provider's token
      credentials = ["kube-ca" "kube-cert" "kube-key" "kubeconfig" "token"];
      identity = true;
      generator = true;
      shared = true;
      robot = ["password" "user"];
      anchorRestarts = true;
      sameStays = true;
    };
  };

  # R34: the decider is a dynamic user with CAP_NET_ADMIN (the anchor)
  # and CAP_NET_RAW (the gateway probe) only, sandboxed; the node's
  # identity and the token are its unit credentials. A new kubelet
  # certificate restarts it.
  test_sandbox = let
    config = (unit base.b1).serviceConfig;
  in {
    expr = {
      dynamic = config.DynamicUser;
      user = config ? User;
      caps = config.CapabilityBoundingSet;
      ambient = config.AmbientCapabilities;
      vtysh = config.SupplementaryGroups;
      inherit (config) NoNewPrivileges ProtectSystem ProtectHome PrivateTmp RestrictAddressFamilies SystemCallFilter;
      watch = base.b1.systemd.paths.floating-ip-web-ip-identity.pathConfig.PathChanged;
      ownKubeconfig = (with' {instances.web-ip.roles.candidate.settings.kubeconfig = "/etc/decider.kubeconfig";}).b1.systemd.paths ? floating-ip-web-ip-identity;
    };
    expected = {
      dynamic = true;
      user = false;
      caps = ["CAP_NET_ADMIN" "CAP_NET_RAW"];
      ambient = ["CAP_NET_ADMIN" "CAP_NET_RAW"];
      vtysh = ["frrvty"];
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
      SystemCallFilter = ["@system-service"];
      watch = ["/var/lib/rancher/rke2/agent/client-kubelet.crt" "/var/lib/rancher/rke2/agent/client-kubelet.key" "/var/lib/rancher/rke2/agent/server-ca.crt"];
      ownKubeconfig = false;
    };
  };

  # D247: a planned shutdown waits for the move; an instance without an
  # entry has nothing to wait for.
  test_leave = {
    expr = {
      inhibits = lib.hasInfix "--what=shutdown --mode=delay" base.b1.systemd.services.floating-ip-web-ip-leave.serviceConfig.ExecStart;
      notOnBackend = base.n3.systemd.services ? floating-ip-web-ip-leave;
    };
    expected = {
      inhibits = true;
      notOnBackend = false;
    };
  };

  # R15d, R16, R17: what the decider is told: the uplink and its
  # gateway (health), the addresses (derived from the entry when not
  # set), the provider record with this candidate's share of the budget.
  test_config = let
    # the config file's text, without building it
    read = config: builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.head (unit config).restartTriggers).text);
    plain = read base.b1;
    robot = read (with' {instances.web-ip.roles.candidate.settings.provider.kind = "hrobot";}).b1;
    derived = read (with' {instances.web-ip.roles.candidate.settings.addresses = null;}).b1;
    # D103: b1 names no target, b2 keeps its own
    unnamed = with' {instances.web-ip.roles.candidate.machines.b1.settings.target = null;};
  in {
    expr = {
      inherit (plain) uplink gateways stage;
      target = {inherit (plain) target target_url;};
      ownTarget = {inherit (read unnamed.b1) target target_url;};
      otherTarget = {inherit (read unnamed.b2) target target_url;};
      provider = removeAttrs plain.provider ["command"];
      robot = removeAttrs robot.provider ["command"];
      inherit (derived) addresses;
      kube = plain.kube_credentials;
    };
    expected = {
      uplink = "uplink";
      # the entry is IPv4 only
      gateways = ["203.0.113.1"];
      # an action is a list of commands (the entry's, then a site's hook)
      stage = [["edge-entry" "stage" "web"]];
      # a target that is set is used as it is
      target = {
        target = "101";
        target_url = null;
      };
      # none: the decider asks Hetzner Cloud's metadata service
      ownTarget = {
        target = null;
        target_url = "http://169.254.169.254/hetzner/v1/metadata/instance-id";
      };
      otherTarget = {
        target = "102";
        target_url = null;
      };
      # two candidates share the instance's budget
      provider = {
        timeout = 30;
        reads_per_hour = 600;
        moves_per_hour = 60;
      };
      robot = {
        timeout = 150;
        reads_per_hour = 30;
        moves_per_hour = 10;
      };
      addresses = ["198.51.100.10"];
      kube = {
        kubeconfig = "kubeconfig";
        client-certificate = "kube-cert";
        client-key = "kube-key";
        certificate-authority = "kube-ca";
      };
    };
  };

  # The export the kube services render the Lease from.
  test_export = {
    expr = {inherit (exported.floating_ip) lease candidates;};
    expected = {
      lease = "floating-ip-web-ip";
      candidates = ["b1" "b2"];
    };
  };

  # The eval errors.
  test_assertions = {
    expr = {
      notBorder = failedAssertion (with' {instances.web-ip.roles.candidate.machines.n3.settings.target = "103";}).n3 "no border or entry of an edge instance";
      notFloating = failedAssertion (with' {instances.web-ip.roles.candidate.settings.entry = "fixed";}).b1 "is no 'floating' entry";
      deadline = failedAssertion (with' {instances.web-ip.roles.candidate.settings.lease.renewDeadline = 20;}).b1 "renewDeadline";
      # R16: a floating address outside the entry
      outside = failedAssertion (with' {instances.web-ip.roles.candidate.settings.addresses = ["198.51.100.11"];}).b1 "lies outside the entry";
      # R17: Robot needs a move timeout well over its 110 s switch
      robotTimeout =
        failedAssertion
        (with' {
          instances.web-ip.roles.candidate.settings.provider = {
            kind = "hrobot";
            timeout = 110;
          };
        }).b1 "Hetzner Robot switch";
      robotDefault = failedAssertion (with' {instances.web-ip.roles.candidate.settings.provider.kind = "hrobot";}).b1 "floating-ip/";
      # R17: the holder's own reads exceed its share of the budget
      verifyBudget =
        failedAssertion
        (with' {
          instances.web-ip.roles.candidate.settings = {
            provider = {
              kind = "hrobot";
              readsPerHour = 20;
            };
            verifyEvery = 60;
          };
        }).b1 "exceed a candidate's share";
      # D103: only Hetzner Cloud tells a server its own id
      robotTarget =
        failedAssertion
        (with' {
          instances.web-ip.roles.candidate = {
            settings.provider.kind = "hrobot";
            machines.b1.settings.target = null;
          };
        }).b1 "'target' is not set on 'b1'";
      commandTarget =
        failedAssertion
        (with' {
          instances.web-ip.roles.candidate = {
            settings.provider.command = ["/run/current-system/sw/bin/my-provider"];
            machines.b1.settings.target = null;
          };
        }).b1 "'target' is not set on 'b1'";
      hcloudTarget = failedAssertion (with' {instances.web-ip.roles.candidate.machines.b1.settings.target = null;}).b1 "floating-ip/";
      clean = failedAssertion base.b1 "floating-ip/";
    };
    expected = {
      notBorder = true;
      notFloating = true;
      deadline = true;
      outside = true;
      robotTimeout = true;
      robotDefault = false;
      verifyBudget = true;
      robotTarget = true;
      commandTarget = true;
      hcloudTarget = false;
      clean = false;
    };
  };
}
