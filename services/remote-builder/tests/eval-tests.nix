{
  module,
  clanLib,
  lib,
  ...
}: let
  machines =
    lib.genAttrs ["builder" "laptop" "desk"]
    (_: {nixpkgs.hostPlatform = "x86_64-linux";})
    // {
      # as on a real fleet: Nix for root and wheel only
      builder = {
        nixpkgs.hostPlatform = "x86_64-linux";
        nix.settings.allowed-users = ["root" "@wheel"];
      };
    };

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

  # Two public vars only (`vars/`): laptop's client key of
  # `remote-builder` and the CI key of `ci-builders`. Everything else is
  # in the state before `clan vars generate`.
  fleetOf = machines: inventoryInstances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit machines;
      modules.remote-builder = module;
      inventory.instances = inventoryInstances;
    }).config.nixosConfigurations;
  fleet = fleetOf machines;
  # the fleet with one more module on the builder machine
  builderWith = extra: (fleetOf (machines // {builder.imports = [machines.builder extra];}) instances).builder.config;
  base = fleet instances;
  # a variant of the fleet: `patch` over the two instances
  with' = patch: fleet (lib.recursiveUpdate instances patch);

  builder = base.builder.config;
  laptop = base.laptop.config;
  desk = base.desk.config;
  sshdOf = instance: builder.environment.etc."remote-builder/${instance}/sshd_config".text;
  keysOf = instance: lib.filter (line: line != "") (lib.splitString "\n" builder.environment.etc."remote-builder/${instance}/authorized_keys".text);
  publicVar = path: lib.trim (builtins.readFile (./vars + "/${path}/value"));
  forced = ''restrict,command="${builder.nix.package}/bin/nix-daemon --stdio" '';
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
        keyFiles = ["remote-builder/ci-builders/authorized_keys" "remote-builder/ci-builders/sshd_config" "remote-builder/remote-builder/authorized_keys" "remote-builder/remote-builder/sshd_config"];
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
    # DP-B4: public keys only, the store protocol only, modern
    # algorithms only, early cut-offs. Each line is a whole line of the
    # instance sshd's config.
    test_sshdHardening = {
      expr = let
        lines = lib.splitString "\n" (sshdOf "remote-builder");
      in
        lib.filter (line: !(lib.elem line lines)) [
          "UsePAM no"
          "AllowUsers rb-remote-builder"
          "AuthenticationMethods publickey"
          "PasswordAuthentication no"
          "KbdInteractiveAuthentication no"
          "HostbasedAuthentication no"
          "PermitRootLogin no"
          "ForceCommand ${builder.nix.package}/bin/nix-daemon --stdio"
          "PermitTTY no"
          "PermitUserRC no"
          "PermitUserEnvironment no"
          "PermitTunnel no"
          "DisableForwarding yes"
          "AllowTcpForwarding no"
          "AllowStreamLocalForwarding no"
          "AllowAgentForwarding no"
          "X11Forwarding no"
          "PermitListen none"
          "PermitOpen none"
          "KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com,curve25519-sha256,curve25519-sha256@libssh.org"
          "Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com"
          "MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com,umac-128-etm@openssh.com"
          "HostKeyAlgorithms ssh-ed25519"
          "PubkeyAcceptedAlgorithms ssh-ed25519,sk-ssh-ed25519@openssh.com"
          "LoginGraceTime 20"
          "MaxAuthTries 3"
          "ClientAliveInterval 30"
          "ClientAliveCountMax 4"
          "LogLevel VERBOSE"
        ];
      expected = [];
    };
    # DP-B4: every key line is `restrict` with the forced command: a
    # client's, the CI key, an extra key. The CI key is authorized like a
    # client key and is no trusted Nix user on an untrusted instance.
    test_authorizedKeysRestricted = {
      expr = {
        client = keysOf "remote-builder";
        ci = keysOf "ci-builders";
        ciUntrusted = lib.elem "rb-ci-builders" builder.nix.settings.trusted-users;
        extra = (with' {remote-builder.roles.server.machines.builder.settings.authorizedKeys = ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExtraKeyForTheEvalTestOnly0000000000000000 extra"];}).builder.config.environment.etc."remote-builder/remote-builder/authorized_keys".text;
      };
      expected = {
        client = [(forced + publicVar "per-machine/laptop/remote-builder-client/id_ed25519.pub")];
        ci = [(forced + publicVar "shared/ci-builders-ci/id_ed25519.pub")];
        ciUntrusted = false;
        extra = forced + publicVar "per-machine/laptop/remote-builder-client/id_ed25519.pub" + "\n" + forced + "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExtraKeyForTheEvalTestOnly0000000000000000 extra\n";
      };
    };
    # DP-B4: an extra key carries no options of its own and is ed25519.
    test_authorizedKeysChecked = let
      option = ((import module {inherit clanLib;}).roles.server.interface {inherit lib;}).options.authorizedKeys;
      accepts = option.type.nestedTypes.elemType.check;
    in {
      expr = map accepts [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA== a comment"
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAI="
        "command=\"sh\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA=="
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIA== a comment\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB=="
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ=="
      ];
      expected = [true true false false false];
    };
    # DP-B4: the instance sshd runs sandboxed with a short capability
    # set.
    test_sshdSandbox = {
      expr = let
        sc = builder.systemd.services.remote-builder-remote-builder-sshd.serviceConfig;
      in {
        inherit (sc) NoNewPrivileges ProtectSystem ProtectHome PrivateTmp PrivateDevices ProtectProc RestrictNamespaces RestrictSUIDSGID LockPersonality SystemCallFilter RestrictAddressFamilies ReadWritePaths;
        caps = sc.CapabilityBoundingSet;
        noAdmin = !(lib.elem "CAP_SYS_ADMIN" sc.CapabilityBoundingSet || lib.elem "CAP_SYS_PTRACE" sc.CapabilityBoundingSet || lib.elem "CAP_NET_ADMIN" sc.CapabilityBoundingSet);
      };
      expected = {
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectProc = "invisible";
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        SystemCallFilter = ["@system-service" "chroot"];
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
        ReadWritePaths = ["/nix/var/nix/daemon-socket"];
        caps = ["CAP_AUDIT_WRITE" "CAP_CHOWN" "CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH" "CAP_FOWNER" "CAP_KILL" "CAP_NET_BIND_SERVICE" "CAP_SETGID" "CAP_SETUID" "CAP_SYS_CHROOT"];
        noAdmin = true;
      };
    };
    # DP-B1: the machine cannot quietly trust an untrusted instance or
    # let its builds leave the sandbox.
    test_trustLeaks = let
      extra = builderWith;
    in {
      expr = {
        everyone = failedAssertion (extra {nix.settings.trusted-users = ["*"];}) "trusts the user";
        theUser = failedAssertion (extra {nix.settings.trusted-users = ["rb-ci-builders"];}) "ci-builders";
        relaxed = failedAssertion (extra {nix.settings.sandbox = "relaxed";}) "must run in the sandbox";
      };
      expected = {
        everyone = true;
        theUser = true;
        relaxed = true;
      };
    };
    # DP-B1: the daemon admits the instance users beside the machine's
    # own list; a machine that sets no list is told to, instead of
    # silently losing `*`.
    test_allowedUsers = let
      bare = (fleetOf (machines // {builder = {nixpkgs.hostPlatform = "x86_64-linux";};}) instances).builder.config;
      open = builderWith {nix.settings.allowed-users = ["*"];};
    in {
      expr = {
        allowed = lib.sort lib.lessThan builder.nix.settings.allowed-users;
        clean = failedAssertion builder "allowed-users";
        bare = failedAssertion bare "sets no nix.settings.allowed-users";
        open = lib.elem "*" open.nix.settings.allowed-users && !(failedAssertion open "allowed-users");
        client = laptop.nix.settings.allowed-users;
      };
      expected = {
        allowed = ["@wheel" "rb-ci-builders" "rb-remote-builder" "root"];
        clean = false;
        bare = true;
        open = true;
        client = ["*"];
      };
    };
    # DP-B3: one slice per machine. Two instances with the same bound
    # render it once; different bounds are an error, never a module
    # merge conflict.
    test_sliceAcrossInstances = {
      expr = let
        same =
          (with' {
            remote-builder.roles.server.machines.builder.settings.resources.memoryMax = "50%";
            ci-builders.roles.server.machines.builder.settings.resources.memoryMax = "50%";
          }).builder.config;
        different = (with' {remote-builder.roles.server.machines.builder.settings.resources.cpuWeight = 50;}).builder.config;
      in {
        same = same.systemd.slices.remote-builder.sliceConfig.MemoryMax;
        sameClean = failedAssertion same "remote-builder:";
        different = failedAssertion different "set different resources";
        differentEvaluates = different.systemd.slices ? remote-builder;
      };
      expected = {
        same = "50%";
        sameClean = false;
        different = true;
        differentEvaluates = false;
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
          "StrictHostKeyChecking yes"
          "UpdateHostKeys no"
        ];
        plainName = lib.hasInfix "Host builder\n" laptop.programs.ssh.extraConfig;
        desk = map (s: lib.hasInfix s desk.programs.ssh.extraConfig) [
          "Host ci-builders-builder\n"
          "HostName builder"
          "Port 2222"
        ];
      };
      expected = {
        laptop = [true true true true true true true true];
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
