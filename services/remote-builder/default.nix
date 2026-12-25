# Remote Nix builders in the style of nixbuild.net (specs/remote-builder.md;
# DP-B1 to DP-B3). A server offers builds over `ssh-ng`; every client
# machine sends its builds there with its own clan-generated key.
#
# Each instance has its OWN sshd on the server: own port, own host key,
# own user, forced `nix-daemon --stdio`. The machine's sshd and its host
# keys are never touched, and two instances work side by side (DP-B2).
#
# Trust is named (DP-B1). `untrusted` (the default): the instance's user
# is no trusted Nix user, so a client cannot put a path of its choice
# into the server's store; the server signs what it builds. `trusted`:
# every key of the instance is root on the server's store, and such a
# server serves no other instance (asserted).
#
# An instance key speaks the Nix store protocol and nothing else (DP-B4):
# public keys only (ed25519), modern algorithms only, every key line
# `restrict` with the forced command, and the instance sshd runs in a
# systemd sandbox with a short capability set.
#
# Every generator, user, unit, alias and known-hosts entry carries the
# instance name.
{clanLib, ...}: let
  hashOf = builtins.hashString "sha256";
  # the instance's port, when none is set: stable, and the same on the
  # server and its clients
  derivedPort = lib: instanceName: 22000 + lib.mod (lib.fromHexString (builtins.substring 0 6 (hashOf instanceName))) 1000;
  portOf = lib: instanceName: settings:
    if settings.port != null
    then settings.port
    else derivedPort lib instanceName;
  # a login name has at most 31 characters
  userOf = instanceName:
    if builtins.stringLength instanceName <= 28
    then "rb-${instanceName}"
    else "rb-${builtins.substring 0 12 (hashOf instanceName)}";
  aliasOf = instanceName: server: "${instanceName}-${server}";
  # DP-B4: the algorithms an instance sshd accepts. Post-quantum and
  # x25519 key exchange, AEAD ciphers only (the MACs apply to none of
  # them; listed so no weaker one is ever negotiated), ed25519 keys only.
  crypto = {
    kex = ["mlkem768x25519-sha256" "sntrup761x25519-sha512" "sntrup761x25519-sha512@openssh.com" "curve25519-sha256" "curve25519-sha256@libssh.org"];
    ciphers = ["chacha20-poly1305@openssh.com" "aes256-gcm@openssh.com" "aes128-gcm@openssh.com"];
    macs = ["hmac-sha2-512-etm@openssh.com" "hmac-sha2-256-etm@openssh.com" "umac-128-etm@openssh.com"];
    keys = ["ssh-ed25519" "sk-ssh-ed25519@openssh.com"];
  };
  # one public key: `<type> <base64> [comment]`, one line, no options
  # (the service writes every line's options itself)
  keyPattern = "(ssh-ed25519|sk-ssh-ed25519@openssh\\.com) [A-Za-z0-9+/]+={0,2}( [^\n\r]*)?";
in {
  _class = "clan.service";
  manifest = {
    name = "remote-builder";
    description = "nixbuild.net-style remote nix builders over ssh-ng: an own sshd per instance, per-machine client keys, named trust";
    readme = builtins.readFile ./README.md;
    categories = ["System"];
  };

  roles = {
    server = {
      description = "Build machine: serves builds over ssh-ng to the instance's client keys, through the instance's own sshd";
      interface = {lib, ...}: {
        options = {
          address = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Address clients connect to (IP or DNS name). null: the machine name.";
          };
          port = lib.mkOption {
            type = lib.types.nullOr lib.types.port;
            default = null;
            description = "TCP port of the instance's sshd. null derives one from the instance name (22000 to 22999).";
          };
          openFirewall = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Open the instance's port in the machine's firewall.";
          };
          trust = lib.mkOption {
            type = lib.types.enum ["untrusted" "trusted"];
            default = "untrusted";
            description = ''
              `untrusted`: the instance's user is no trusted Nix user. A
              client may build, and may upload only paths signed by a key
              the server trusts (its caches, itself). An input a client
              built on its own is refused: such a client sets
              `nix.settings.max-jobs = 0`, so everything is built here.
              `trusted`: every key of the instance may put any path into
              the server's store, and so decides what every other user of
              that store receives. A server of a trusted instance serves
              no other instance.
            '';
          };
          systems = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = ["x86_64-linux"];
            description = "Systems the server builds natively.";
          };
          emulatedSystems = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = ["aarch64-linux"];
            description = "Systems the server builds under binfmt (qemu-user). They are offered without the features `kvm` and `nixos-test`: an emulated build has no KVM (DP-B3).";
          };
          maxJobs = lib.mkOption {
            type = lib.types.ints.positive;
            default = 16;
            description = "Builds a client may run on the server at once (buildMachines maxJobs).";
          };
          speedFactor = lib.mkOption {
            type = lib.types.ints.positive;
            default = 10;
            description = "Preference relative to other builders, the local machine counting 1.";
          };
          supportedFeatures = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = ["benchmark" "big-parallel" "kvm" "nixos-test"];
            description = "Nix system features the server advertises for its native systems and clients route by (kvm/nixos-test: VM tests).";
          };
          resources = {
            cpuWeight = lib.mkOption {
              type = lib.types.ints.between 1 10000;
              default = 20;
              description = "CPU weight of the slice every build of this machine runs in (the default of a unit is 100): under load the machine's own services come first (DP-B3). One slice per machine: every instance this machine serves sets the same value (asserted).";
            };
            memoryMax = lib.mkOption {
              type = lib.types.str;
              default = "80%";
              description = "Memory limit of that slice (a systemd size or a percentage of the machine's memory). A build that passes it is killed; the daemon and the machine stay up. Every instance this machine serves sets the same value (asserted).";
            };
          };
          ciKey.enabled = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Generate a CI key pair (shared clan var `<instance>-ci`)
              and authorize its public half like a client key: the same
              `restrict` line, the same trust as the instance. The
              private half is never deployed to a machine; the operator
              hands it to CI:
              `clan vars get <server> <instance>-ci/id_ed25519`.
              Give CI an instance of its own (best: a machine of its own).
            '';
          };
          authorizedKeys = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching keyPattern);
            default = [];
            description = "Extra public keys allowed to build (keys not managed by clan): `ssh-ed25519` or `sk-ssh-ed25519@openssh.com`, one line each, without options. The service writes every line's options (`restrict` and the forced command).";
          };
        };
      };

      perInstance = {
        instanceName,
        roles,
        settings,
        machine,
        ...
      }: {
        nixosModule = {
          config,
          lib,
          pkgs,
          ...
        }: let
          inherit (config.clan.core.vars) generators;
          hostKeyGen = "${instanceName}-host-key";
          signGen = "${instanceName}-signing-key";
          ciGen = "${instanceName}-ci";
          ciPub = generators.${ciGen}.files."id_ed25519.pub";
          user = userOf instanceName;
          port = portOf lib instanceName settings;
          unit = "remote-builder-${instanceName}-sshd";

          # Each client's public key, once `clan vars generate <client>`
          # has created it; clients without one yet are skipped.
          clientKeys = lib.filter (key: key != null) (map (client:
              clanLib.getPublicValue {
                flake = config.clan.core.settings.directory;
                machine = client;
                generator = "${instanceName}-client";
                file = "id_ed25519.pub";
                default = null;
              })
            (lib.attrNames (roles.client.machines or {})));
          keys = map lib.trim (
            clientKeys
            ++ lib.optional (settings.ciKey.enabled && ciPub.exists) ciPub.value
            ++ settings.authorizedKeys
          );
          # DP-B4: the store protocol and nothing else. ForceCommand in
          # the sshd config says the same; the key line holds on its own.
          forced = "${config.nix.package}/bin/nix-daemon --stdio";
          keyLine = key: ''restrict,command="${forced}" ${key}'';
          signPub = clanLib.getPublicValue {
            flake = config.clan.core.settings.directory;
            machine = machine.name;
            generator = signGen;
            file = "key.pub";
            default = null;
          };

          # ahead of clan-core's defaults (`mkDefault`), behind anything
          # the machine sets itself
          builderDefault = lib.mkOverride 900;

          sshdConfig = config.environment.etc."remote-builder/${instanceName}/sshd_config".source;
          sshdConfigText = ''
            Port ${toString port}
            HostKey ${generators.${hostKeyGen}.files.ssh_host_ed25519_key.path}
            PidFile none
            # the instance's user has no password and no PAM stack of its
            # own: a key is the only way in
            UsePAM no
            AllowUsers ${user}
            AuthenticationMethods publickey
            PubkeyAuthentication yes
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            PermitRootLogin no
            HostbasedAuthentication no
            AuthorizedKeysFile /etc/remote-builder/${instanceName}/authorized_keys
            StrictModes yes
            ForceCommand ${forced}
            PermitTTY no
            PermitUserRC no
            PermitUserEnvironment no
            PermitTunnel no
            DisableForwarding yes
            AllowTcpForwarding no
            AllowStreamLocalForwarding no
            AllowAgentForwarding no
            X11Forwarding no
            PermitListen none
            PermitOpen none
            GatewayPorts no
            PrintMotd no
            PrintLastLog no
            # DP-B4: modern algorithms only, ed25519 keys only
            KexAlgorithms ${lib.concatStringsSep "," crypto.kex}
            Ciphers ${lib.concatStringsSep "," crypto.ciphers}
            MACs ${lib.concatStringsSep "," crypto.macs}
            HostKeyAlgorithms ssh-ed25519
            PubkeyAcceptedAlgorithms ${lib.concatStringsSep "," crypto.keys}
            # a slow or guessing client is cut early; a dead one is
            # dropped after two minutes (its build slot is freed).
            # MaxStartups and PerSourcePenalties keep sshd's defaults.
            LoginGraceTime 20
            MaxAuthTries 3
            ClientAliveInterval 30
            ClientAliveCountMax 4
            # the key fingerprint of every login goes to the journal
            LogLevel VERBOSE
          '';
        in {
          clan.core.vars.generators = {
            # The instance's own host key, pinned on the clients: no
            # TOFU prompt (nix-daemon's ssh cannot answer one).
            ${hostKeyGen} = {
              files = {
                ssh_host_ed25519_key.restartUnits = ["${unit}.service"];
                "ssh_host_ed25519_key.pub".secret = false;
              };
              runtimeInputs = [pkgs.openssh];
              script = ''
                ssh-keygen -t ed25519 -N "" -C "" -f "$out"/ssh_host_ed25519_key
              '';
            };

            # The server signs what it builds: a path it built for one
            # client is accepted again when another client uploads it.
            ${signGen} = {
              files = {
                key.restartUnits = ["nix-daemon.service"];
                "key.pub".secret = false;
              };
              runtimeInputs = [pkgs.nix];
              script = ''
                nix-store --generate-binary-cache-key ${instanceName}-${machine.name}-1 "$out"/key "$out"/key.pub
              '';
            };

            ${ciGen} = lib.mkIf settings.ciKey.enabled {
              share = true;
              files = {
                # Operator-only: handed to CI, never uploaded anywhere.
                id_ed25519.deploy = false;
                "id_ed25519.pub".secret = false;
              };
              runtimeInputs = [pkgs.openssh];
              script = ''
                ssh-keygen -t ed25519 -N "" -C "${ciGen}" -f "$out"/id_ed25519
              '';
            };
          };

          # `*`: no password, and not a locked account (sshd without PAM
          # refuses a locked one)
          users.users.${user} = {
            isSystemUser = true;
            group = user;
            hashedPassword = "*";
            shell = pkgs.bashInteractive;
            description = "remote-builder instance ${instanceName}";
          };
          users.groups.${user} = {};
          # the instance sshd's config: readable at /etc, run from the store
          environment.etc."remote-builder/${instanceName}/sshd_config".text = sshdConfigText;
          environment.etc."remote-builder/${instanceName}/authorized_keys" = {
            text = lib.concatMapStrings (key: keyLine key + "\n") keys;
            mode = "0444";
          };

          systemd.services.${unit} = {
            description = "remote-builder ${instanceName}: its own sshd (DP-B2)";
            wantedBy = ["multi-user.target"];
            after = ["network.target"];
            restartTriggers = [sshdConfig];
            serviceConfig = {
              ExecStartPre = "${pkgs.openssh}/bin/sshd -t -f ${sshdConfig}";
              ExecStart = "${pkgs.openssh}/bin/sshd -D -e -f ${sshdConfig}";
              Restart = "always";
              RestartSec = 2;
              KillMode = "process";

              # DP-B4: the sandbox. sshd keeps what it needs to switch
              # to the instance user (setuid, setgid, its privsep
              # chroot, signalling its children); a session process only
              # reaches the daemon socket. Builds run in nix-daemon's
              # own unit, not here.
              CapabilityBoundingSet = [
                "CAP_AUDIT_WRITE"
                "CAP_CHOWN"
                "CAP_DAC_OVERRIDE"
                "CAP_DAC_READ_SEARCH"
                "CAP_FOWNER"
                "CAP_KILL"
                "CAP_NET_BIND_SERVICE"
                "CAP_SETGID"
                "CAP_SETUID"
                "CAP_SYS_CHROOT"
              ];
              NoNewPrivileges = true;
              ProtectSystem = "strict";
              ReadWritePaths = ["/nix/var/nix/daemon-socket"];
              ProtectHome = true;
              PrivateTmp = true;
              PrivateDevices = true;
              ProtectProc = "invisible";
              ProtectClock = true;
              ProtectHostname = true;
              ProtectKernelLogs = true;
              ProtectKernelModules = true;
              ProtectKernelTunables = true;
              ProtectControlGroups = true;
              RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              LockPersonality = true;
              SystemCallArchitectures = "native";
              # chroot: sshd's privilege separation
              SystemCallFilter = ["@system-service" "chroot"];
              SystemCallErrorNumber = "EPERM";
              UMask = "0077";
            };
            unitConfig.StartLimitIntervalSec = 0;
          };

          # sshd's privilege separation user, on a machine that runs no
          # sshd of its own
          users.users.sshd = lib.mkIf (!config.services.openssh.enable) {
            isSystemUser = true;
            group = "sshd";
            description = "SSH privilege separation user";
          };
          users.groups.sshd = lib.mkIf (!config.services.openssh.enable) {};

          networking.firewall.allowedTCPPorts = lib.optional settings.openFirewall port;

          nix.settings = {
            trusted-users = lib.mkIf (settings.trust == "trusted") [user];
            secret-key-files = [generators.${signGen}.files.key.path];
            trusted-public-keys = lib.optional (signPub != null) (lib.trim signPub);
            system-features = settings.supportedFeatures;
            max-jobs = builderDefault "auto";
            cores = builderDefault 0;
            # Fetch dependencies from caches here instead of streaming
            # them from the client: an untrusted client's own copy is
            # refused.
            builders-use-substitutes = true;
            # Keep room for builds: collect garbage when the store disk
            # runs low.
            min-free = builderDefault (20 * 1024 * 1024 * 1024);
            max-free = builderDefault (100 * 1024 * 1024 * 1024);
          };
          nix.gc = {
            automatic = lib.mkDefault true;
            dates = lib.mkDefault "weekly";
            options = lib.mkDefault "--delete-older-than 14d";
          };

          # DP-B3: the build slice is the machine's (one daemon), so it
          # is rendered once, in `perMachine`.

          # Non-native systems via qemu-user (sets extra-platforms).
          boot.binfmt.emulatedSystems = settings.emulatedSystems;
        };
      };
    };

    client = {
      description = "Machine that sends its builds to every server of the instance";
      perInstance = {
        instanceName,
        roles,
        ...
      }: {
        nixosModule = {
          config,
          lib,
          pkgs,
          ...
        }: let
          clientGen = "${instanceName}-client";
          keyFile = config.clan.core.vars.generators.${clientGen}.files.id_ed25519.path;
          user = userOf instanceName;

          servers =
            lib.mapAttrsToList (name: server: let
              inherit (server) settings;
            in {
              inherit name settings;
              alias = aliasOf instanceName name;
              port = portOf lib instanceName settings;
              address =
                if settings.address != null
                then settings.address
                else name;
              hostKey = clanLib.getPublicValue {
                flake = config.clan.core.settings.directory;
                machine = name;
                generator = "${instanceName}-host-key";
                file = "ssh_host_ed25519_key.pub";
                default = null;
              };
            })
            (roles.server.machines or {});
          # An emulated build has no KVM: it is offered without the
          # features that need one (DP-B3).
          emulatedFeatures = lib.subtractLists ["kvm" "nixos-test"];
        in {
          clan.core.vars.generators.${clientGen} = {
            files = {
              # Read by nix-daemon (root) when it opens the ssh connection.
              id_ed25519 = {};
              "id_ed25519.pub".secret = false;
            };
            runtimeInputs = [pkgs.openssh];
            script = ''
              ssh-keygen -t ed25519 -N "" -C "${instanceName}@${config.clan.core.settings.machine.name}" -f "$out"/id_ed25519
            '';
          };

          nix = {
            distributedBuilds = true;
            settings.builders-use-substitutes = true;
            buildMachines =
              lib.concatMap (
                server:
                  lib.optional (server.settings.systems != []) {
                    # the ssh alias below carries the address and the port
                    hostName = server.alias;
                    protocol = "ssh-ng";
                    sshUser = user;
                    sshKey = keyFile;
                    inherit (server.settings) systems maxJobs speedFactor supportedFeatures;
                  }
                  ++ lib.optional (server.settings.emulatedSystems != []) {
                    hostName = server.alias;
                    protocol = "ssh-ng";
                    sshUser = user;
                    sshKey = keyFile;
                    systems = server.settings.emulatedSystems;
                    inherit (server.settings) maxJobs speedFactor;
                    supportedFeatures = emulatedFeatures server.settings.supportedFeatures;
                  }
              )
              servers;
          };

          programs.ssh = {
            extraConfig =
              lib.concatMapStrings (server: ''
                Host ${server.alias}
                  HostName ${server.address}
                  Port ${toString server.port}
                  User ${user}
                  IdentityFile ${keyFile}
                  IdentitiesOnly yes
                  HostKeyAlias ${server.alias}
                  # only the pinned instance key; never learn a new one
                  StrictHostKeyChecking yes
                  UpdateHostKeys no
                  # Fail fast when the builder is down so nix falls back
                  # to the next machine or a local build instead of
                  # waiting on the kernel's ~2 min TCP SYN retries, and
                  # drop a dead mid-build connection after ~45s.
                  ConnectTimeout 5
                  ConnectionAttempts 1
                  ServerAliveInterval 15
                  ServerAliveCountMax 3
              '')
              servers;

            knownHosts = lib.listToAttrs (map (server: {
              name = server.alias;
              value = {
                hostNames = [server.alias];
                publicKey = server.hostKey;
              };
            }) (lib.filter (server: server.hostKey != null) servers));
          };
        };
      };
    };
  };

  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {
      config,
      lib,
      ...
    }: let
      served = lib.filter (name: (instances.${name}.roles.server.machines or {}) ? ${machine.name}) (lib.attrNames instances);
      settingsOf = name: instances.${name}.roles.server.machines.${machine.name}.settings;
      trusted = lib.filter (name: (settingsOf name).trust == "trusted") served;
      untrusted = lib.subtractLists trusted served;
      ports = map (name: portOf lib name (settingsOf name)) served;
      # one slice per machine: every served instance must name the same
      # bound
      resources = lib.unique (map (name: (settingsOf name).resources) served);
      shownResources = lib.concatMapStringsSep ", " (name: "${name}: cpuWeight ${toString (settingsOf name).resources.cpuWeight}, memoryMax ${(settingsOf name).resources.memoryMax}") served;
      # an untrusted instance's user is trusted after all when the
      # machine trusts everyone, the user or its group
      trustedUsers = config.nix.settings.trusted-users or [];
      # DP-B1: an untrusted user reaches the daemon only through
      # `allowed-users`; without it the daemon drops the connection
      # right after the handshake
      servedUsers = map userOf served;
      allowedUsers = config.nix.settings.allowed-users or [];
      leaks =
        lib.filter (name: let
          user = userOf name;
        in
          lib.any (entry: lib.elem entry trustedUsers) ["*" user "@${user}"])
        untrusted;
    in {
      # DP-B3: every build of the machine runs in one slice. The bound is
      # the daemon's, so it holds for the machine's own builds too.
      systemd.slices.remote-builder = lib.mkIf (served != [] && lib.length resources == 1) {
        description = "Nix builds (remote-builder, DP-B3)";
        sliceConfig = {
          CPUWeight = lib.mkDefault (lib.head resources).cpuWeight;
          MemoryMax = lib.mkDefault (lib.head resources).memoryMax;
          MemorySwapMax = lib.mkDefault 0;
        };
      };
      # Added to the machine's list. A machine that sets none loses
      # NixOS's default `*` (a list option takes the defined values
      # only); the assertion below makes it say so.
      nix.settings.allowed-users = lib.mkIf (served != []) servedUsers;
      systemd.services.nix-daemon.serviceConfig = lib.mkIf (served != []) {
        Slice = "remote-builder.slice";
        # a build killed for memory does not take the daemon along
        OOMPolicy = "continue";
      };

      assertions = [
        {
          # DP-B1: a trust domain is a machine (one store, one daemon)
          assertion = trusted == [] || lib.length served == 1;
          message = "remote-builder: '${machine.name}' is the server of the trusted instance ${lib.concatStringsSep ", " trusted} and of ${toString (lib.length served - 1)} more. A trusted client decides what every other user of this store receives: a server of a trusted instance serves no other instance (DP-B1)";
        }
        {
          assertion = lib.length (lib.unique ports) == lib.length ports;
          message = "remote-builder: two instances on '${machine.name}' have the same port (${lib.concatMapStringsSep ", " toString ports}); set 'port' on one";
        }
        {
          assertion = lib.length resources <= 1;
          message = "remote-builder: the instances on '${machine.name}' set different resources (${shownResources}). They share one daemon and one slice: set the same resources.cpuWeight and resources.memoryMax on each (DP-B3)";
        }
        {
          # DP-B1: an untrusted client may not leave the sandbox
          # (`__noChroot` under `relaxed`)
          assertion = untrusted == [] || config.nix.settings.sandbox == true;
          message = "remote-builder: '${machine.name}' serves the untrusted instance(s) ${lib.concatStringsSep ", " untrusted} with nix.settings.sandbox = ${builtins.toJSON config.nix.settings.sandbox}. An untrusted client's build must run in the sandbox: set it to true (DP-B1)";
        }
        {
          assertion = served == [] || lib.subtractLists servedUsers allowedUsers != [];
          message = "remote-builder: '${machine.name}' sets no nix.settings.allowed-users. The service adds the instance users (${lib.concatStringsSep ", " servedUsers}) and so replaces NixOS's default [\"*\"]: no other user could use Nix. Set it on the machine: [\"*\"] keeps every user, [\"root\" \"@wheel\"] narrows it (DP-B1)";
        }
        {
          assertion = leaks == [];
          message = "remote-builder: '${machine.name}' has nix.settings.trusted-users = ${builtins.toJSON trustedUsers}, which trusts the user of the untrusted instance(s) ${lib.concatStringsSep ", " leaks}. Name the trust with `trust = \"trusted\"` instead (DP-B1)";
        }
      ];
    };
  };
}
