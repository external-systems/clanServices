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
#
# An instance may also, or only, move the gateway of a cloud site
# (`gateway`, specs/site.md §5, D163): the provider's routes for the
# linked sites' ranges are moved as the addresses are, and the holder is
# told to hold the site's links.
{clanLib, ...}: {lib, ...}: let
  inherit (lib) mkOption types;
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  isV6 = lib.hasInfix ":";
  addressOf = prefix: builtins.head (lib.splitString "/" prefix);
  # What a built-in provider needs, and the share of the provider's own
  # limit an instance spends (specs/floating-ip.md §7): Hetzner Cloud
  # 3600 requests an hour per project; Robot 100 reads and 50 switches
  # an hour per account, and a switch of 90 to 110 s (limit L11).
  providerDefaults = {
    hcloud = {
      timeout = 30;
      readsPerHour = 1200;
      movesPerHour = 120;
    };
    hrobot = {
      timeout = 150;
      readsPerHour = 60;
      movesPerHour = 20;
    };
    command = {
      timeout = 30;
      readsPerHour = 600;
      movesPerHour = 60;
    };
  };
  # Robot's switch takes up to 110 s: a move must be allowed well over it
  robotTimeout = 130;
  # Where a server reads its own name at the provider (D103;
  # specs/floating-ip.md §7): Hetzner Cloud's metadata service answers a
  # server with its id. Robot and an own program have no such answer.
  targetUrls.hcloud = "http://169.254.169.254/hetzner/v1/metadata/instance-id";
in {
  _class = "clan.service";
  manifest = {
    name = "floating-ip";
    description = "Moves a provider's floating address to a healthy edge border: a Lease lock, health, fail static, a pluggable provider";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["edge" "ingress" "node_transport" "private_network" "kube_cluster"];
      out = ["floating_ip"];
    };
  };

  roles.candidate = {
    description = "A border that may hold the floating address";
    interface = {
      options = {
        entry = mkOption {
          type = types.nullOr (types.strMatching "[A-Za-z0-9_-]+");
          default = null;
          description = "The `floating` entry of the machine's edge instance that this address is. Null: the instance moves no address, only a site's gateway (`gateway`).";
        };
        ingress = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["front"];
          description = ''
            `ingress` instances whose written `addresses` this instance
            moves, as one (D219). The role `primary` names their entry
            machine; the candidates are their cold standbys (`standby`)
            and nodes of a cluster. No `entry` then.
          '';
        };
        primaryDownAfter = mkOption {
          type = types.ints.between 2 600;
          default = 6;
          description = "Seconds a candidate must have seen the primary not answer before its vote says it is down. A restart of Traefik takes 2 to 4.";
        };
        quorum = mkOption {
          type = types.nullOr types.ints.positive;
          default = null;
          description = "How many candidates must agree on what they see of the primary. Null: more than half.";
        };
        return = {
          auto = mkOption {
            type = types.bool;
            default = true;
            description = "The address goes back to the primary by itself. False: only on `floating-ip-<instance> primary`.";
          };
          after = mkOption {
            type = types.ints.between 0 86400;
            default = 600;
            description = "Seconds the primary must have been well before that. Each return drops the connections that are open.";
          };
        };
        serveGrace = mkOption {
          type = types.ints.between 5 600;
          default = 60;
          description = "Seconds a standby has to answer after it began to serve. Then one that does not gives the address to the next.";
        };
        gateway = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "cloud";
          description = ''
            The `site` instance of kind `hcloud` whose links to other
            sites this instance's holder holds (specs/site.md §5, D163).
            The candidates are the site's gateways. The ranges of the
            linked sites are moved like addresses: the provider is asked
            `holder <range>` and `move <range> <target>`, a route of the
            site's private network to the holder. Only a
            `provider.command` knows routes today: with a built-in
            provider it is an evaluation error. Null: no gateway moves.
          '';
        };
        addresses = mkOption {
          type = types.nullOr (types.listOf types.str);
          default = null;
          description = "What the provider is asked about and moves: the floating addresses, as the provider names them (an IPv4 address, an address of the IPv6 /64). Null: the first address of each of the entry's prefixes (one per IPv6 /64), as Hetzner Cloud and Robot name a floating IP or failover subnet. Each address lies in the entry (eval error otherwise).";
        };
        target = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "The provider's name for THIS machine (Hetzner Cloud: the server id; Robot: the server's main IP). Null, with `hcloud` only: the decider reads the server's own id from Hetzner Cloud's metadata service when it starts, so no server id is written down (D103). Robot and a `provider.command` need it (eval error when null). Account data: it comes from the fleet's private values, never from this repo.";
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
            type = types.nullOr (types.ints.between 5 600);
            default = null;
            description = "Seconds one provider call may take; then the decider kills it and the address stays. A failing move is retried no sooner. Null: 30, and 150 for `hrobot`, whose switch takes up to 110 s (limit L11; below ${toString robotTimeout} is an eval error).";
          };
          readsPerHour = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "The instance's own budget of provider reads an hour, all candidates together (each candidate gets its share); a read over it is not made and the address stays. Null: 1200 for `hcloud` (of 3600 a project), 60 for `hrobot` (of 100 an account), 600 for a `command`.";
          };
          movesPerHour = mkOption {
            type = types.nullOr types.ints.positive;
            default = null;
            description = "The instance's own budget of provider moves an hour, all candidates together. Null: 120 for `hcloud`, 20 for `hrobot` (of 50 an account), 60 for a `command`.";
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
          description = "A kubeconfig with the node's identity that embeds its certificates and key. Null: the k3s or rke2 kubelet kubeconfig of this machine and the files it names. The decider gets them as systemd credentials (it runs as a dynamic user).";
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
      ownEdge = lib.optionals (settings.entry != null) (edgeOf machine.name);
      # --- the fronts that move (D219)
      primaries = builtins.attrNames (roles.primary.machines or {});
      primary = lib.findFirst (_: true) null primaries;
      moves = settings.ingress != [];
      ingressOf = name: instance:
        lib.findFirst (_: true) null (map (value: value.ingress) (builtins.filter (value: (value.ingress.instance or "") == instance) (
          builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "ingress" && scope.machineName == name) exports)
        )));
      writtenOf = front: map (t: t.address) (builtins.filter (t: t.kind == "address") (front.dns.targets.ipv4 ++ front.dns.targets.ipv6));
      primaryFronts = lib.optionals (primary != null) (builtins.filter (f: f != null) (map (ingressOf primary) settings.ingress));
      frontAddresses = lib.unique (lib.concatMap writtenOf primaryFronts);
      transport = name:
        builtins.filter (a: a != null) (lib.concatMap (value: [(value.node_transport.ipv4 or null) (value.node_transport.ipv6 or null)])
          (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == name) exports)));
      ping = address: port: "http://${
        if isV6 address
        then "[${address}]"
        else address
      }:${toString port}/ping";
      votes = lib.genAttrs candidates (name: "${lease}-vote-${name}");
      quorum =
        if settings.quorum != null
        then settings.quorum
        else builtins.length candidates / 2 + 1;
      isNode = name: lib.any (value: (value.kube_cluster.members or {}) ? ${name}) (builtins.attrValues (clanLib.selectExports (_: true) exports));
      frontProblems =
        lib.optional (!moves && primaries != []) "the role `primary` is for an instance that moves the addresses of `ingress` instances: name them in `ingress`"
        ++ lib.optionals moves (
          lib.optional (builtins.length primaries != 1) "`ingress` needs exactly one machine in the role `primary`, and there are ${toString (builtins.length primaries)}"
          ++ lib.optional (lib.elem primary candidates) "'${toString primary}' is `primary` and `candidate`: the primary is watched by others"
          ++ lib.optional (settings.entry != null) "`entry` and `ingress` are both set: one instance moves one of them"
          ++ lib.optional (!isNode machine.name) "'${machine.name}' is no node of a cluster: the lock is there (D216)"
          ++ lib.optional (quorum > builtins.length candidates) "`quorum` is ${toString quorum}, and there are ${toString (builtins.length candidates)} candidates"
          ++ lib.optional (primary != null && transport primary == []) "no address of '${primary}' is known: put it in a `site` with this machine"
          ++ lib.concatMap (instance: let
            mine = ingressOf machine.name instance;
            its = ingressOf primary instance;
          in
            if primary == null
            then []
            else if its == null || its.standby
            then ["'${primary}' is no serving entry machine of the ingress instance '${instance}'"]
            else if mine == null || !mine.standby
            then ["'${machine.name}' is no `standby` of the ingress instance '${instance}': it would answer nothing, or all the time"]
            else lib.optional (writtenOf mine != writtenOf its) "the ingress instance '${instance}' has other `addresses` on '${machine.name}' than on '${primary}'")
          settings.ingress
        );
      entry =
        if ownEdge == []
        then null
        else (builtins.head ownEdge).entries.${settings.entry} or null;
      kind =
        if settings.provider.command != null
        then "command"
        else settings.provider.kind;
      pick = name:
        if settings.provider.${name} != null
        then settings.provider.${name}
        else providerDefaults.${kind}.${name};
      timeout = pick "timeout";
      # this candidate's share of the instance's budget
      share = name: lib.max 1 ((pick name) / builtins.length candidates);
      # the entry's prefixes, as the provider names them: one address
      # each, one per IPv6 /64
      prefixes =
        if entry == null
        then []
        else entry.addresses;
      v4Prefixes = builtins.filter (prefix: !(isV6 prefix)) prefixes;
      v6Prefixes = builtins.filter isV6 prefixes;
      net64 = prefix: "${addressOf prefix}/64";
      onePer64 =
        lib.foldl' (kept: prefix:
          if lib.any (other: cidr.overlap (net64 other) prefix) kept
          then kept
          else kept ++ [prefix]) []
        v6Prefixes;
      addresses =
        if settings.addresses != null
        then settings.addresses
        else if moves
        then
          # a provider knows an IPv6 floating address as its /64
          builtins.filter (a: !(isV6 a)) frontAddresses
          ++ lib.foldl' (kept: a:
            if lib.any (other: cidr.overlap (net64 other) "${a}/128") kept
            then kept
            else kept ++ [a]) [] (builtins.filter isV6 frontAddresses)
        else map (prefix: cidr.v4ToString (cidr.parse prefix).start) v4Prefixes ++ map (prefix: cidr.v6ToString (cidr.parse prefix).start) onePer64;
      inEntry = address:
        if isV6 address
        then lib.any (prefix: cidr.overlap "${address}/64" prefix) v6Prefixes
        else lib.any (prefix: cidr.contains prefix "${address}/32") v4Prefixes;
      outside = builtins.filter (address: !(inEntry address)) addresses;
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
          inherit (settings) gateway;
          votes = lib.optionalAttrs moves votes;
          primary =
            if moves
            then primary
            else null;
        };
      };

      nixosModule = {
        config,
        pkgs,
        ...
      }: let
        # specs/site.md §5: what `site` set on this machine for the
        # gateway this instance moves
        site =
          if settings.gateway == null
          then null
          else config.clanServices.siteGateway.${settings.gateway} or null;
        routes = lib.optionals (site != null) site.routes;
        moved = addresses ++ routes;
        # the holder's own reads: one per address every `verifyEvery`
        verifyReads = builtins.length moved * ((3600 + settings.verifyEvery - 1) / settings.verifyEvery);
        actions = action:
          lib.optional (settings.entry != null) ["edge-entry" action settings.entry]
          ++ lib.optional (site != null) [site.hook action]
          # a standby that is about to get the address starts at once: its
          # first answer and the provider's move take about as long
          ++ map (instance: [
            "ingress-standby"
            (
              if action == "release"
              then "rest"
              else "serve"
            )
            instance
          ])
          settings.ingress;
        # What an operator says to the holder, with the node's identity.
        ctl = pkgs.writeShellApplication {
          name = "floating-ip-${instanceName}";
          runtimeInputs = [pkgs.kubectl pkgs.jq];
          text = ''
            export KUBECONFIG=${kubeFiles.kubeconfig}
            lock() { kubectl -n kube-system get configmap ${lease} -o json; }
            case "''${1:-status}" in
              status) lock | jq '.data' ;;
              standby | primary) lock | jq --arg to "$1" '.data.request = $to' | kubectl replace -f - > /dev/null; echo "asked for: $1" ;;
              *) echo "floating-ip-${instanceName} [status|standby|primary]" >&2; exit 2 ;;
            esac
          '';
        };
        program = name: file:
          pkgs.writers.writePython3Bin name {
            flakeIgnore = ["E501" "E731" "W503"];
          } (builtins.readFile file);
        providers = program "floating-ip-providers" ./floating_ip/providers.py;
        builtIn = pkgs.writeShellScriptBin "floating-ip-${settings.provider.kind}" ''
          exec ${lib.getExe providers} ${settings.provider.kind} "$@"
        '';
        decider = program "floating-ip-decider" ./floating_ip/decider.py;
        unitName = "floating-ip-${instanceName}";
        # The node's identity, as credentials of the unit: the kubelet's
        # files are root's own, the decider is a dynamic user.
        agentDir =
          if config.services.k3s.enable or false
          then "/var/lib/rancher/k3s/agent"
          else "/var/lib/rancher/rke2/agent";
        kubeFiles =
          if settings.kubeconfig != null
          then {inherit (settings) kubeconfig;}
          else {
            kubeconfig = "${agentDir}/kubelet.kubeconfig";
            kube-cert = "${agentDir}/client-kubelet.crt";
            kube-key = "${agentDir}/client-kubelet.key";
            kube-ca = "${agentDir}/server-ca.crt";
          };
        # kubectl's flag for each file (a flag overrides the path the
        # kubeconfig names)
        kubeFlags =
          {kubeconfig = "kubeconfig";}
          // lib.optionalAttrs (settings.kubeconfig == null) {
            client-certificate = "kube-cert";
            client-key = "kube-key";
            certificate-authority = "kube-ca";
          };
        gateways =
          lib.optional (v4Prefixes != [] && ownEdge != [] && (builtins.head ownEdge).gateway4 != null) (builtins.head ownEdge).gateway4
          ++ lib.optional (v6Prefixes != [] && ownEdge != [] && (builtins.head ownEdge).gateway6 != null) (builtins.head ownEdge).gateway6;
        # written while this machine shuts down (D247)
        leaving = "/run/${unitName}-leaving";
        # A planned reboot moves the address first (D247). The inhibitor
        # keeps the shutdown waiting: the decider gives the lock up at
        # once, and the entry is released here when the next holder has
        # the address. Nobody takes it: the shutdown goes on after 45 s.
        leave = pkgs.writeShellApplication {
          name = "${unitName}-leave";
          runtimeInputs = [pkgs.systemd pkgs.coreutils "/run/current-system/sw"];
          text = ''
            rm -f ${leaving}
            echo armed
            while read -r line; do
              case "$line" in
                *true*)
                  touch ${leaving}
                  for _ in $(seq 90); do
                    if [ "$(edge-entry status ${settings.entry})" = "${settings.entry} released" ]; then
                      echo "the entry is released: the shutdown goes on"
                      exit 0
                    fi
                    sleep 0.5
                  done
                  echo "no other machine took the address in 45 s: the shutdown goes on" >&2
                  exit 0
                  ;;
              esac
            done < <(busctl monitor --system --json=short --match "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForShutdown'")
          '';
        };
        configFile = pkgs.writeText "floating-ip-${instanceName}.json" (builtins.toJSON {
          instance = instanceName;
          inherit leaving;
          metrics = "/run/${unitName}/metrics.prom";
          node = machine.name;
          addresses = moved;
          inherit gateways;
          inherit (settings) target entry;
          # `local`: the holder serves with its own pods and no FRR runs
          # for the entry, so the decider does not ask it. `none`: no
          # entry moves, only a site's gateway.
          entry_kind =
            if settings.entry == null
            then "none"
            else if ownEdge == []
            then "ecmp"
            else (builtins.head ownEdge).kind;
          # asked when `target` is null (hcloud only, asserted below)
          target_url =
            if settings.target == null
            then targetUrls.${kind} or null
            else null;
          uplink =
            if ownEdge == []
            then null
            else (builtins.head ownEdge).uplink;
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
          provider = {
            command =
              if settings.provider.command != null
              then settings.provider.command
              else [(lib.getExe builtIn)];
            inherit timeout;
            reads_per_hour = share "readsPerHour";
            moves_per_hour = share "movesPerHour";
          };
          # each a list of commands: the entry's anchor, the site's links
          hold = actions "hold";
          stage = actions "stage";
          release = actions "release";
          # the old holder's, until the new one has the address: only an
          # `edge` entry knows it (D235)
          yield = lib.optional (settings.entry != null) ["edge-entry" "yield" settings.entry];
          lease = {
            namespace = "kube-system";
            name = lease;
            inherit (settings.lease) duration tick;
            renew_deadline = settings.lease.renewDeadline;
          };
          verify_every = settings.verifyEvery;
          release_after = settings.releaseAfter;
          healthy_for = settings.healthyFor;
          takeover_grace = settings.takeoverGrace;
          serve_grace = settings.serveGrace;
          local_health = map (instance: [(ping "127.0.0.1" (ingressOf machine.name instance).healthPort)]) (lib.optionals (frontProblems == []) settings.ingress);
          primary =
            if !moves || frontProblems != []
            then null
            else {
              name = primary;
              inherit (roles.primary.machines.${primary}.settings) target;
              health = map (front: map (a: ping a front.healthPort) (transport primary)) primaryFronts;
              inherit votes quorum;
              down_after = settings.primaryDownAfter;
              return_auto = settings.return.auto;
              return_after = settings.return.after;
            };
          kube_credentials = kubeFlags;
        });
        credentialFiles =
          if settings.provider.credentials != null
          then settings.provider.credentials
          else lib.genAttrs credentialNames (name: config.clan.core.vars.generators.${tokenGenerator}.files.${name}.path);
        differing =
          builtins.filter (name: let
            other = roles.candidate.machines.${name}.settings;
          in
            other.provider != settings.provider || other.entry != settings.entry || other.gateway != settings.gateway || other.ingress != settings.ingress || other.quorum != settings.quorum || other.return != settings.return || other.primaryDownAfter != settings.primaryDownAfter || other.addresses != settings.addresses || other.lease != settings.lease)
          candidates;
      in {
        imports = [../../lib/site-gateway-hook.nix];

        assertions =
          map (problem: {
            assertion = false;
            message = "floating-ip/${instanceName}: ${problem}";
          })
          frontProblems
          ++ [
            {
              assertion = settings.entry != null || settings.gateway != null || moves;
              message = "floating-ip/${instanceName}: '${machine.name}' names no 'entry', no 'gateway' and no 'ingress': the instance would move nothing";
            }
            {
              assertion = settings.gateway == null || site != null;
              message = "floating-ip/${instanceName}: 'gateway' names '${toString settings.gateway}', and '${machine.name}' is no gateway of a `site` instance of that name with kind `hcloud` that is linked to another site (specs/site.md §5): give the machine the site's role `gateway`, or remove 'gateway'";
            }
            {
              # step 7 fills this with the cloud's own route API
              assertion = settings.gateway == null || settings.provider.command != null;
              message = "floating-ip/${instanceName}: 'gateway' is set with the built-in provider '${settings.provider.kind}', which moves addresses and no routes yet (specs/site.md §10 step 7). Name a 'provider.command' that answers `holder <range>` and `move <range> <target>` for a route of the site's network";
            }
            {
              assertion = settings.entry == null || ownEdge != [];
              message = "floating-ip/${instanceName}: '${machine.name}' is a candidate and no border of an edge instance. A floating address is an edge entry: the border spreads it (specs/edge-ecmp.md)";
            }
            {
              assertion = ownEdge == [] || (entry != null && entry.kind == "floating" && lib.elem machine.name entry.candidates);
              message = "floating-ip/${instanceName}: '${toString settings.entry}' is no 'floating' entry of the edge border '${machine.name}'";
            }
            {
              assertion = differing == [];
              message = "floating-ip/${instanceName}: the candidates ${lib.concatStringsSep ", " differing} differ from '${machine.name}' in 'provider', 'entry', 'gateway', 'ingress', 'quorum', 'return', 'primaryDownAfter', 'addresses' or 'lease'. Set them on the role: one instance has one provider and one address set";
            }
            {
              assertion = settings.target != null || targetUrls ? ${kind};
              message = "floating-ip/${instanceName}: 'target' is not set on '${machine.name}'. Only Hetzner Cloud tells a server its own id (its metadata service, provider kind 'hcloud'): set 'target' to the server's main IP for 'hrobot', or to the name a 'provider.command' expects";
            }
            {
              assertion = settings.lease.renewDeadline < settings.lease.duration;
              message = "floating-ip/${instanceName}: 'lease.renewDeadline' must be below 'lease.duration': a holder must stop acting before another may take over";
            }
            {
              assertion = moved != [] || (settings.entry == null && site == null);
              message = "floating-ip/${instanceName}: 'addresses' is empty";
            }
            {
              # R16: the floating address is the entry the border steers
              assertion = entry == null || outside == [];
              message = "floating-ip/${instanceName}: ${lib.concatStringsSep ", " outside} lies outside the entry '${toString settings.entry}' (${lib.concatStringsSep ", " prefixes}): the provider would move an address no border steers. An IPv4 address lies in an entry prefix, an IPv6 address's /64 overlaps one";
            }
            {
              assertion = kind != "hrobot" || timeout >= robotTimeout;
              message = "floating-ip/${instanceName}: 'provider.timeout' is ${toString timeout} s; a Hetzner Robot switch takes up to 110 s (limit L11): set at least ${toString robotTimeout}";
            }
            {
              assertion = verifyReads <= share "readsPerHour";
              message = "floating-ip/${instanceName}: the holder's own reads (${toString verifyReads} an hour: ${toString (builtins.length moved)} address(es) every ${toString settings.verifyEvery} s) exceed a candidate's share of 'provider.readsPerHour' (${toString (share "readsPerHour")}): raise 'verifyEvery'";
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

        environment.systemPackages = [builtIn] ++ lib.optional moves ctl;

        # R34: the decider and its provider run as a dynamic user that
        # holds the node's identity and the provider's credentials as
        # unit credentials (readable by it alone), with CAP_NET_ADMIN for
        # the anchor (`edge-entry`) and CAP_NET_RAW for the probe of the
        # uplink's gateway, and nothing else.
        systemd.services.${unitName} = {
          description = "floating-ip ${instanceName}: the decider (DP-K22)";
          wantedBy = ["multi-user.target"];
          after = ["network-online.target" "frr.service"];
          wants = ["network-online.target"];
          path = [pkgs.kubectl pkgs.iproute2 pkgs.iputils "/run/current-system/sw"];
          environment =
            {HOME = "/run/${unitName}";}
            // lib.optionalAttrs (settings.provider.endpoint != null) {FLOATING_IP_ENDPOINT = settings.provider.endpoint;};
          restartTriggers = [configFile];
          serviceConfig = {
            ExecStart = "${lib.getExe decider} ${configFile}";
            LoadCredential =
              lib.mapAttrsToList (name: path: "${name}:${path}") kubeFiles
              ++ lib.mapAttrsToList (name: path: "${name}:${path}") (lib.optionalAttrs (settings.provider.command == null || settings.provider.credentials != null) credentialFiles);
            Restart = "always";
            RestartSec = 5;
            DynamicUser = true;
            # vtysh: FRR's health and drain (no FRR runs for an entry
            # of the kind `local`)
            SupplementaryGroups =
              lib.optional moves "ingress-standby"
              ++ lib.optional (settings.entry != null && (ownEdge == [] || (builtins.head ownEdge).kind != "local")) "frrvty";
            RuntimeDirectory = unitName;
            AmbientCapabilities = ["CAP_NET_ADMIN" "CAP_NET_RAW"];
            CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_NET_RAW"];
            NoNewPrivileges = true;
            ProtectSystem = "strict";
            ProtectHome = true;
            PrivateTmp = true;
            PrivateDevices = true;
            ProtectKernelTunables = true;
            ProtectKernelModules = true;
            ProtectKernelLogs = true;
            ProtectControlGroups = true;
            ProtectClock = true;
            ProtectHostname = true;
            ProtectProc = "invisible";
            RestrictNamespaces = true;
            RestrictRealtime = true;
            RestrictSUIDSGID = true;
            LockPersonality = true;
            MemoryDenyWriteExecute = true;
            RemoveIPC = true;
            UMask = "0077";
            RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
            SystemCallArchitectures = "native";
            SystemCallFilter = ["@system-service"];
            SystemCallErrorNumber = "EPERM";
          };
          unitConfig.StartLimitIntervalSec = 0;
        };
        systemd.services."${unitName}-leave" = lib.mkIf (settings.entry != null) {
          description = "floating-ip ${instanceName}: move the address before a planned shutdown (a delay inhibitor, D247)";
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=shutdown --mode=delay --who=${unitName} --why=move-the-address ${lib.getExe leave}";
            Restart = "on-failure";
            RestartSec = 5;
          };
        };
        # The kubelet's certificate is copied at the decider's start: a
        # new one (k3s and rke2 renew it when they start) restarts it.
        systemd.paths."${unitName}-identity" = lib.mkIf (settings.kubeconfig == null) {
          description = "floating-ip ${instanceName}: the node's identity changed";
          wantedBy = ["multi-user.target"];
          pathConfig = {
            PathChanged = [kubeFiles.kube-cert kubeFiles.kube-key kubeFiles.kube-ca];
            Unit = "${unitName}-identity.service";
          };
        };
        systemd.services."${unitName}-identity" = lib.mkIf (settings.kubeconfig == null) {
          description = "floating-ip ${instanceName}: restart the decider with the node's new identity";
          serviceConfig.Type = "oneshot";
          script = "${pkgs.systemd}/bin/systemctl try-restart ${unitName}.service";
        };
      };
    };
  };

  roles.primary = {
    description = "The entry machine outside the cluster that has the addresses of `ingress` while it is well. It holds no token and decides nothing: the candidates watch it";
    interface.options.target = mkOption {
      type = types.str;
      description = "The provider's name for this machine (Hetzner Cloud: the server id). The candidates cannot ask for it as for their own (D103). Account data: from the fleet's private values.";
    };
    perInstance = _: {};
  };
}
