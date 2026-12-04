{
  module,
  clanLib,
  lib,
  ...
}: let
  machines =
    lib.genAttrs ["builder" "laptop" "desk"]
    (_: {nixpkgs.hostPlatform = "x86_64-linux";});

  instances = {
    remote-builder = {
      module = {
        name = "remote-builder";
        input = "self";
      };
      roles = {
        server.machines.builder.settings.address = "192.0.2.10";
        client.machines.laptop = {};
      };
    };
    # A second instance: every global is namespaced by instance name.
    ci-builders = {
      module = {
        name = "remote-builder";
        input = "self";
      };
      roles = {
        server.machines.builder.settings = {
          ciKey.enabled = true;
          port = 2222;
        };
        client.machines.desk = {};
      };
    };
  };

  # No vars here: the state every machine is in before
  # `clan vars generate`.
  fleet = inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit machines;
      modules.remote-builder = module;
      inventory.instances = inventoryInstances;
    }).config.nixosConfigurations;
  base = fleet instances;
  # a variant of the fleet: `patch` over the two instances
  with' = patch: fleet (lib.recursiveUpdate instances patch);

  builder = base.builder.config;
  laptop = base.laptop.config;
  desk = base.desk.config;
  failedAssertion = config: needle: lib.any (item: !item.assertion && lib.hasInfix needle item.message) config.assertions;
  generatorNames = c: lib.sort lib.lessThan (lib.attrNames c.clan.core.vars.generators);
in {
  # One whole configuration per role evaluates clean (DP-T5).
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [builder laptop desk];

  server = {
    test_generatorsNamespacedByInstance = {
      expr = lib.filter (n: lib.hasPrefix "remote-builder" n || lib.hasPrefix "ci-builders" n) (generatorNames builder);
      expected = ["ci-builders-ci" "ci-builders-host-key" "ci-builders-signing-key" "remote-builder-host-key" "remote-builder-signing-key"];
    };
    # DP-B2: an own sshd per instance; the machine's sshd and its host
    # keys are not the service's.
    test_ownSshdPerInstance = {
      expr = {
        units = lib.filter (lib.hasPrefix "remote-builder-") (lib.attrNames builder.systemd.services);
        machineSshd = builder.services.openssh.enable;
        machineHostKeys = lib.any (key: lib.hasInfix "host-key" (toString key.path)) builder.services.openssh.hostKeys;
        sshServe = builder.nix.sshServe.enable;
        users = lib.filter (lib.hasPrefix "rb-") (lib.attrNames builder.users.users);
        # 2222 is set, the other is derived from the instance name
        ports = lib.length (lib.unique builder.networking.firewall.allowedTCPPorts);
        set = lib.elem 2222 builder.networking.firewall.allowedTCPPorts;
        keyFiles = lib.sort lib.lessThan (lib.filter (lib.hasPrefix "remote-builder/") (lib.attrNames builder.environment.etc));
      };
      expected = {
        units = ["remote-builder-ci-builders-sshd" "remote-builder-remote-builder-sshd"];
        machineSshd = false;
        machineHostKeys = false;
        sshServe = false;
        users = ["rb-ci-builders" "rb-remote-builder"];
        ports = 2;
        set = true;
        keyFiles = ["remote-builder/ci-builders/authorized_keys" "remote-builder/remote-builder/authorized_keys"];
      };
    };
    # DP-B1: untrusted by default, the CI key off by default; a trusted
    # instance shares its server with no other.
    test_trust = {
      expr = {
        default = lib.filter (lib.hasPrefix "rb-") builder.nix.settings.trusted-users;
        named = lib.filter (lib.hasPrefix "rb-") (fleet {remote-builder = lib.recursiveUpdate instances.remote-builder {roles.server.machines.builder.settings.trust = "trusted";};}).builder.config.nix.settings.trusted-users;
        trustedAlone = let
          fleet = with' {
            remote-builder.roles.server.machines.builder.settings.trust = "trusted";
          };
        in
          failedAssertion fleet.builder.config "serves no other instance";
        samePort = failedAssertion (with' {remote-builder.roles.server.machines.builder.settings.port = 2222;}).builder.config "the same port";
        clean = failedAssertion builder "remote-builder:";
      };
      expected = {
        default = [];
        named = ["rb-remote-builder"];
        trustedAlone = true;
        samePort = true;
        clean = false;
      };
    };
    # DP-B3: the builds run in a slice with a CPU weight and a memory
    # limit.
    test_slice = {
      expr = {
        slice = builder.systemd.services.nix-daemon.serviceConfig.Slice;
        inherit (builder.systemd.slices.remote-builder.sliceConfig) CPUWeight MemoryMax;
      };
      expected = {
        slice = "remote-builder.slice";
        CPUWeight = 20;
        MemoryMax = "80%";
      };
    };
    # Both instances serve builder; list options merge, so compare
    # distinct values.
    test_systemFeatures = {
      expr = lib.sort lib.lessThan (lib.unique builder.nix.settings.system-features);
      expected = ["benchmark" "big-parallel" "kvm" "nixos-test"];
    };
    test_aarch64ByBinfmt = {
      expr = lib.attrNames builder.boot.binfmt.registrations;
      expected = ["aarch64-linux"];
    };
  };

  client = {
    # DP-B3: an emulated system is offered without `kvm`.
    test_buildMachines = {
      expr = map (m: {inherit (m) hostName protocol sshUser systems maxJobs speedFactor supportedFeatures;}) laptop.nix.buildMachines;
      expected = [
        {
          hostName = "remote-builder-builder";
          protocol = "ssh-ng";
          sshUser = "rb-remote-builder";
          systems = ["x86_64-linux"];
          maxJobs = 16;
          speedFactor = 10;
          supportedFeatures = ["benchmark" "big-parallel" "kvm" "nixos-test"];
        }
        {
          hostName = "remote-builder-builder";
          protocol = "ssh-ng";
          sshUser = "rb-remote-builder";
          systems = ["aarch64-linux"];
          maxJobs = 16;
          speedFactor = 10;
          supportedFeatures = ["benchmark" "big-parallel"];
        }
      ];
    };
    test_distributedBuilds = {
      expr = {inherit (laptop.nix) distributedBuilds;};
      expected = {distributedBuilds = true;};
    };
    # DP-B2: the alias carries the instance, so plain `ssh builder` is
    # the machine's own.
    test_sshAlias = {
      expr = {
        laptop = map (s: lib.hasInfix s laptop.programs.ssh.extraConfig) [
          "Host remote-builder-builder\n"
          "HostName 192.0.2.10"
          "User rb-remote-builder"
          "HostKeyAlias remote-builder-builder"
          "ConnectTimeout 5"
          "ServerAliveCountMax 3"
        ];
        plainName = lib.hasInfix "Host builder\n" laptop.programs.ssh.extraConfig;
        desk = map (s: lib.hasInfix s desk.programs.ssh.extraConfig) [
          "Host ci-builders-builder\n"
          "HostName builder"
          "Port 2222"
        ];
      };
      expected = {
        laptop = [true true true true true true];
        plainName = false;
        desk = [true true true];
      };
    };
    test_clientGeneratorPerInstance = {
      expr = {
        laptop = laptop.clan.core.vars.generators ? remote-builder-client;
        desk = desk.clan.core.vars.generators ? ci-builders-client;
        deskOther = desk.clan.core.vars.generators ? remote-builder-client;
      };
      expected = {
        laptop = true;
        desk = true;
        deskOther = false;
      };
    };
    test_noKnownHostBeforeGeneration = {
      expr = laptop.programs.ssh.knownHosts ? remote-builder-builder;
      expected = false;
    };
  };
}
