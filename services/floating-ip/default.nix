# The `floating-ip` clan service (specs/floating-ip.md; DP-K22): move a
# provider's floating address to a healthy border, so a public Service
# keeps one address when a node dies.
#
# Two parts. The DECIDER (this service): a Kubernetes Lease as the lock,
# health, hysteresis, fail static. The PROVIDER: a small program that
# talks to one cloud (`holder`, `move`, `check`); `hcloud` and `hrobot`
# are built in, any other executable may be named.
#
# One role, `candidate`: a machine that may hold the address. A candidate
# is a node of a cluster (the Lease lives there; the node's own kubelet
# identity reads and updates exactly that Lease) and a border of the
# `edge` instance that holds the entry: the decider tells the border
# when it holds the entry (`edge-entry hold`, `release`).
{clanLib, ...}: {lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "clan.service";
  manifest = {
    name = "floating-ip";
    description = "Moves a provider's floating address to a healthy edge border: a Lease lock, health, fail static, a pluggable provider";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["edge"];
      out = ["floating_ip"];
    };
  };

  roles.candidate = {
    description = "A border that may hold the floating address";
    interface = {
      options = {
        entry = mkOption {
          type = types.strMatching "[A-Za-z0-9_-]+";
          description = "The `floating` entry of the machine's edge instance that this address is.";
        };
        addresses = mkOption {
          type = types.listOf types.str;
          description = "What the provider is asked about and moves: the floating addresses, as the provider names them (an IPv4 address, an address of the IPv6 /64).";
        };
        target = mkOption {
          type = types.str;
          description = "The provider's name for THIS machine (Hetzner Cloud: the server id; Robot: the server's main IP). Account data: it comes from the fleet's private values, never from this repo.";
        };
        provider = {
          kind = mkOption {
            type = types.enum ["hcloud" "hrobot"];
            default = "hcloud";
            description = "The built-in provider program: Hetzner Cloud floating IPs or Hetzner Robot failover IPs. One instance has one provider.";
          };
          command = mkOption {
            type = types.nullOr (types.listOf types.str);
            default = null;
            example = ["/run/current-system/sw/bin/my-provider"];
            description = "An own provider program instead of a built-in one (`specs/floating-ip.md` §5: `holder`, `move`, `check`). Never a secret in its arguments.";
          };
          endpoint = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "Another API endpoint for a built-in provider (a mock in a test).";
          };
          credentials = mkOption {
            type = types.nullOr (types.attrsOf types.str);
            default = null;
            example = {token = "/run/keys/hcloud-token";};
            description = "Credential files handed to the provider (systemd `LoadCredential`), by name. Null: a clan var of the instance, asked for once (hcloud: `token`; hrobot: `user`, `password`).";
          };
          timeout = mkOption {
            type = types.ints.between 5 600;
            default = 30;
            description = "Seconds one provider call may take; then the decider kills it and the address stays. Hetzner Robot needs more than 110 (limit L11).";
          };
        };
        lease = {
          duration = mkOption {
            type = types.ints.between 5 300;
            default = 15;
            description = "Seconds a Lease holds without a renewal: the decider's part of a failover after a crash.";
          };
          renewDeadline = mkOption {
            type = types.ints.between 3 300;
            default = 10;
            description = "Seconds after its last renewal in which a holder may still act (self-fencing). Below `duration`.";
          };
          tick = mkOption {
            type = types.ints.between 1 30;
            default = 2;
            description = "Seconds between two rounds of the decider.";
          };
        };
        releaseAfter = mkOption {
          type = types.ints.between 0 600;
          default = 10;
          description = "Seconds a holder must be unhealthy before it gives the Lease up: a rollout or a flapping backend moves nothing.";
        };
        healthyFor = mkOption {
          type = types.ints.between 0 600;
          default = 4;
          description = "Seconds a candidate must be healthy before it takes the Lease.";
        };
        takeoverGrace = mkOption {
          type = types.ints.between 0 3600;
          default = 60;
          description = "Extra seconds a candidate waits whose own reads of the Lease failed: an API outage must not move the address.";
        };
        verifyEvery = mkOption {
          type = types.ints.between 30 86400;
          default = 300;
          description = "Seconds between two reads of the provider by the holder (Robot allows 100 reads an hour).";
        };
        kubeconfig = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "The node's kubelet kubeconfig. Null: the k3s or rke2 one of this machine.";
        };
      };
    };

    perInstance = {
      instanceName,
      roles,
      settings,
      machine,
      exports,
      mkExports,
      ...
    }: let
      candidates = builtins.attrNames roles.candidate.machines;
      lease = "floating-ip-${instanceName}";
      edgeOf = name:
        map (value: value.edge) (
          builtins.filter (value: (value.edge or null) != null && (value.edge.border or false)) (
            builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "edge" && scope.machineName == name) exports)
          )
        );
      ownEdge = edgeOf machine.name;
      entry =
        if ownEdge == []
        then null
        else (builtins.head ownEdge).entries.${settings.entry} or null;
      tokenGenerator = "floating-ip-${instanceName}-credentials";
      credentialNames =
        if settings.provider.kind == "hcloud"
        then ["token"]
        else ["user" "password"];
    in {
      exports = mkExports {
        floating_ip = {
          schemaVersion = 1;
          inherit lease candidates;
        };
      };

      nixosModule = {
        config,
        pkgs,
        ...
      }: let
        program = name: file:
          pkgs.writers.writePython3Bin name {
            flakeIgnore = ["E501" "E731" "W503"];
          } (builtins.readFile file);
        providers = program "floating-ip-providers" ./floating_ip/providers.py;
        builtIn = pkgs.writeShellScriptBin "floating-ip-${settings.provider.kind}" ''
          exec ${lib.getExe providers} ${settings.provider.kind} "$@"
        '';
        decider = program "floating-ip-decider" ./floating_ip/decider.py;
        kubeconfig =
          if settings.kubeconfig != null
          then settings.kubeconfig
          else if config.services.k3s.enable or false
          then "/var/lib/rancher/k3s/agent/kubelet.kubeconfig"
          else "/var/lib/rancher/rke2/agent/kubelet.kubeconfig";
        configFile = pkgs.writeText "floating-ip-${instanceName}.json" (builtins.toJSON {
          instance = instanceName;
          node = machine.name;
          inherit (settings) target addresses entry;
          entry_prefixes =
            if entry == null
            then []
            else entry.addresses;
          # Only logged: a deploy that moves the entry's anchor changes
          # this file, so the decider restarts and holds the new one.
          anchors =
            if entry == null
            then []
            else entry.anchors;
          provider =
            if settings.provider.command != null
            then settings.provider.command
            else [(lib.getExe builtIn)];
          hold = ["edge-entry" "hold" settings.entry];
          release = ["edge-entry" "release" settings.entry];
          lease = {
            namespace = "kube-system";
            name = lease;
            inherit (settings.lease) duration tick;
            renew_deadline = settings.lease.renewDeadline;
          };
          provider_timeout = settings.provider.timeout;
          verify_every = settings.verifyEvery;
          release_after = settings.releaseAfter;
          healthy_for = settings.healthyFor;
          takeover_grace = settings.takeoverGrace;
          inherit kubeconfig;
        });
        credentialFiles =
          if settings.provider.credentials != null
          then settings.provider.credentials
          else lib.genAttrs credentialNames (name: config.clan.core.vars.generators.${tokenGenerator}.files.${name}.path);
        differing = builtins.filter (name: let
          other = roles.candidate.machines.${name}.settings;
        in
          other.provider != settings.provider || other.entry != settings.entry || other.addresses != settings.addresses || other.lease != settings.lease)
        candidates;
      in {
        assertions = [
          {
            assertion = ownEdge != [];
            message = "floating-ip/${instanceName}: '${machine.name}' is a candidate and no border of an edge instance. A floating address is an edge entry: the border spreads it (specs/edge-ecmp.md)";
          }
          {
            assertion = ownEdge == [] || (entry != null && entry.kind == "floating" && lib.elem machine.name entry.candidates);
            message = "floating-ip/${instanceName}: '${settings.entry}' is no 'floating' entry of the edge border '${machine.name}'";
          }
          {
            assertion = differing == [];
            message = "floating-ip/${instanceName}: the candidates ${lib.concatStringsSep ", " differing} differ from '${machine.name}' in 'provider', 'entry', 'addresses' or 'lease'. Set them on the role: one instance has one provider and one address set";
          }
          {
            assertion = settings.lease.renewDeadline < settings.lease.duration;
            message = "floating-ip/${instanceName}: 'lease.renewDeadline' must be below 'lease.duration': a holder must stop acting before another may take over";
          }
          {
            assertion = settings.addresses != [];
            message = "floating-ip/${instanceName}: 'addresses' is empty";
          }
        ];

        # The provider's credentials: asked for once, shared by the
        # candidates, never in the store or in an argument.
        clan.core.vars.generators.${tokenGenerator} = lib.mkIf (settings.provider.credentials == null && settings.provider.command == null) {
          share = true;
          prompts = lib.genAttrs credentialNames (name: {
            description = "floating-ip ${instanceName}: the ${settings.provider.kind} ${name}";
            type = "hidden";
            persist = true;
          });
          files = lib.genAttrs credentialNames (_: {
            restartUnits = ["floating-ip-${instanceName}.service"];
          });
        };

        environment.systemPackages = [builtIn];

        systemd.services."floating-ip-${instanceName}" = {
          description = "floating-ip ${instanceName}: the decider (DP-K22)";
          wantedBy = ["multi-user.target"];
          after = ["network-online.target" "frr.service"];
          wants = ["network-online.target"];
          path = [pkgs.kubectl pkgs.iproute2 "/run/current-system/sw"];
          environment = lib.optionalAttrs (settings.provider.endpoint != null) {FLOATING_IP_ENDPOINT = settings.provider.endpoint;};
          restartTriggers = [configFile];
          serviceConfig = {
            ExecStart = "${lib.getExe decider} ${configFile}";
            LoadCredential = lib.mapAttrsToList (name: path: "${name}:${path}") (lib.optionalAttrs (settings.provider.command == null || settings.provider.credentials != null) credentialFiles);
            Restart = "always";
            RestartSec = 5;
          };
          unitConfig.StartLimitIntervalSec = 0;
        };
      };
    };
  };
}
