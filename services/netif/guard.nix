# netif's lockout guard (specs/netif.md N25, N51; specs/netif.md
# §3.1, §3.2). IfState has no rollback, and a bad change on a headless
# machine cuts the only way in.
#
# This file holds the guard's options, the manifest (what the guard
# tests: only what netif declared) and the `netif-guard` command. The
# program that applies, verifies and rolls back is `netif-apply`
# (apply.py); host.nix builds the bundle and runs it as
# `ifstate.service`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  ip = import ../../lib/ip.nix {inherit lib;};
  cfg = config.clanServices.netif;
  inherit (cfg) guard;
  isV6 = lib.hasInfix ":";
  mode = config.clanServices.networking.mode.name;

  # What netif-apply tests (specs/netif.md N51; specs/netif.md
  # §3.1): only what netif declared. Every obligation names a netif
  # link or a declared target (I5).
  familyOf = address:
    if isV6 address
    then 6
    else 4;
  physicalNames = builtins.attrNames (
    lib.filterAttrs (_: interface: (interface.link.kind or null) == "physical") (config.networking.ifstate.settings.interfaces or {})
  );
  # DP-N1, DP-N10: the deploy link is proven on its own, always, and
  # cannot be exempt. It is the link that holds the deploy target's
  # address. When the target is a name or a leased address the link is
  # not known at evaluation: then every link that owns a default route
  # counts as the deploy link (the deploy leaves by one of them).
  targetHost = config.clan.core.networking.targetHost or null;
  targetAddress =
    if targetHost == null
    then null
    else ip.normalizeAddress (ip.targetHostAddress targetHost);
  holdsTarget = l:
    targetAddress != null && lib.any (address: ip.normalizeAddress (ip.addressFromCIDR address) == targetAddress) (l.static4 ++ l.static6);
  knownDeployLinks = builtins.attrNames (lib.filterAttrs (_: holdsTarget) cfg.links);
  deployLinks =
    if knownDeployLinks != []
    then knownDeployLinks
    else builtins.attrNames (lib.filterAttrs (_: l: l.guardRole != "exempt" && (l.defaultSource4 != null || l.defaultSource6 != null)) cfg.links);
  roleOf = dev: l:
    if lib.elem dev deployLinks
    then "deploy"
    else l.guardRole;
  # An exempt link is not in the manifest: its addresses, gateways,
  # leases and defaults are not tested.
  judged = lib.filterAttrs (dev: l: roleOf dev l != "exempt") cfg.links;
  defaultOf = dev: family: source: gateway:
    lib.optional (source != null) (
      {
        inherit dev family source;
      }
      // lib.optionalAttrs (source == "static") {inherit gateway;}
    );
  manifest = {
    version = 2;
    physical = physicalNames;
    # deploy | required | watched, per link (apply.py: the guard's rule)
    roles = lib.mapAttrs roleOf judged;
    # R29: one digest of each link's configuration (its netif facts and
    # its IfState interface). A boot judges only the paths of links whose
    # digest differs from the last good network's (apply.py boot_before).
    links =
      lib.mapAttrs (
        dev: l:
          builtins.hashString "sha256" (builtins.toJSON {
            link = l;
            interface = config.networking.ifstate.settings.interfaces.${dev} or null;
          })
      )
      judged;
    addresses = lib.concatLists (
      lib.mapAttrsToList (dev: l: map (address: {inherit dev address;}) (l.static4 ++ l.static6)) judged
    );
    gateways = lib.concatLists (
      lib.mapAttrsToList (
        dev: l:
          map (address: {
            inherit dev address;
            family = familyOf address;
          }) (lib.filter (gateway: gateway != null) [l.gateway4 l.gateway6])
      )
      judged
    );
    defaults = lib.concatLists (
      lib.mapAttrsToList (
        dev: l: defaultOf dev 4 l.defaultSource4 l.gateway4 ++ defaultOf dev 6 l.defaultSource6 l.gateway6
      )
      judged
    );
    # A DHCPv4 lease is a path out only on a second WAN: a link
    # with its own routing table and no main default of netif's. Where
    # netif owns the default, the default is the path. A link without a
    # table takes no router (`nogateway`), so its lease is no way out.
    # DHCPv6 never carries a route. The test also wants the lease's
    # `proto dhcp` default, in some table, with its gateway answering.
    leases = lib.concatLists (
      lib.mapAttrsToList (
        dev: l:
          lib.optional (l.dhcp4 && l.defaultSource4 == null && l.policyTable != null) {
            inherit dev;
            family = 4;
          }
      )
      judged
    );
    targets =
      map (
        t:
          (
            if t.port != null
            then {
              kind = "tcp";
              inherit (t) address port;
            }
            else if t.interface != null
            then {
              kind = "neigh";
              inherit (t) address;
              dev = t.interface;
            }
            else {
              kind = "ping";
              inherit (t) address;
            }
          )
          # judged in every run, like a required link (apply.py: role_of)
          // lib.optionalAttrs t.required {required = true;}
      )
      guard.targets;
    dhcp = lib.attrNames (lib.filterAttrs (_: l: l.dhcp4 || l.dhcp6) cfg.links);
    hotplug = map (lib.removePrefix "^") cfg.hotplug.interfaces;
    inherit (cfg) guestBridges routeMetric;
  };
  cli = pkgs.writeShellApplication {
    name = "netif-guard";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.jq
      pkgs.systemd
    ];
    text = ''
      state=/var/lib/netif/guard/${mode}
      case "''${1:-status}" in
        status)
          echo "mode:     ${mode}"
          echo "bundle:   ${cfg.bundle}"
          echo "active:   $(readlink /run/netif/active 2>/dev/null || echo none)"
          echo "good:     $(readlink "$state/good" 2>/dev/null || echo none)"
          echo "bad:      $(cat "$state/bad" 2>/dev/null || echo none)"
          echo "replaces: ${
        if guard.replaces == null
        then "not set"
        else guard.replaces
      }"
          jq . /run/netif/guard/status.json 2>/dev/null || echo "no run yet in this boot"
          ;;
        retry)
          rm -f "$state/bad"
          systemctl reset-failed ifstate.service 2>/dev/null || true
          exec systemctl restart ifstate.service
          ;;
        force)
          echo "netif-guard: applying ${cfg.bundle} without the guard; nothing is recorded" >&2
          exec ${cfg.applyCommand} --no-guard ${cfg.bundle}
          ;;
        *)
          echo "usage: netif-guard status|retry|force" >&2
          exit 2
          ;;
      esac
    '';
  };
in {
  options.clanServices.netif.guard = {
    enable = mkOption {
      type = types.bool;
      default = !(config.services.xserver.enable || config.services.displayManager.enable || config.programs.gamescope.enable);
      defaultText = lib.literalExpression "true on a machine without a display manager or gamescope";
      description = ''
        After every network apply, test what netif declared: its static
        addresses, its default routes, its gateways and the declared
        targets. A new network configuration must prove itself;
        otherwise the machine goes back to the last one that passed and
        stays there (specs/netif.md N51). Every deploy re-proves the
        network: a deploy while the gateway or a target is down fails
        (switch-to-configuration exits 4), also one that changed
        nothing in the network. On by default on headless machines,
        where a bad change cuts the only way in.
      '';
    };
    timeout = mkOption {
      type = types.ints.between 5 300;
      default = 45;
      description = "Seconds the guard waits for every obligation to pass. A good apply returns as soon as all passed.";
    };
    replaces = mkOption {
      type = types.nullOr (types.strMatching "/nix/store/[a-z0-9]{32}-netif-bundle");
      default = null;
      example = "/nix/store/…-netif-bundle";
      description = ''
        The one-shot override for a planned move to a network where the
        last good configuration can never work again (a renumbering, a
        new uplink). Set it to the last good bundle, as 'netif-guard
        status' prints it under 'good'. When this generation's network
        fails its checks and the named last good network fails them
        too, this generation's network is applied and recorded as good
        without proof. It works once: afterwards the last good bundle
        is another one and the value matches nothing. It never applies
        while the last good network still answers: then a failing
        generation is rolled back as always (specs/netif.md N51, O5).
      '';
    };
    manifest = mkOption {
      internal = true;
      readOnly = true;
      type = types.attrs;
      default = manifest;
      defaultText = lib.literalMD "built from 'clanServices.netif.links' and 'guard.targets'";
      description = "What the guard tests, as written to the bundle's manifest.json (specs/netif.md N51). The eval tests read it.";
    };
    targets = mkOption {
      default = [];
      example = lib.literalExpression ''[{address = "192.0.2.10"; port = 22;}]'';
      description = ''
        Addresses that must answer besides the gateways, for example
        the machine you deploy from (specs/netif.md N36). With 'port'
        the guard opens a TCP connection; with 'interface' it asks for
        a layer-2 answer on that link; with neither it pings.
      '';
      type = types.listOf (
        types.submodule {
          options = {
            address = mkOption {
              type = ip.types.address;
              description = "IPv4 or IPv6 address.";
            };
            interface = mkOption {
              type = types.nullOr (types.strMatching "[^[:space:]/:|]{1,15}");
              default = null;
              description = "Link to ask for a layer-2 answer on (an on-link address).";
            };
            port = mkOption {
              type = types.nullOr types.port;
              default = null;
              description = "TCP port that must accept a connection.";
            };
            required = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Judge this target in every run, like a required link.
                Off: the target is watched, so one that was already down
                before a change does not block it. On: a change is
                refused while the target is down. The proof against a
                neighbour that answers ARP for the gateway's address is a
                required TCP target (specs/netif.md §4.8).
              '';
            };
          };
        }
      );
    };
  };

  config = lib.mkIf (cfg.transaction && guard.enable) {
    environment.systemPackages = [cli];
    # DP-N3, DP-N5: nobody has to restart ifstate.service by hand after a
    # fault outside the machine (`undecided`, `unchanged-unproven`) or a
    # killed transaction. The timer never applies into a fault that is
    # still there, and never touches a decided outcome (apply.py:
    # retry_step). No `Restart=` on ifstate.service: the unit's timeout
    # ends in a rollback, and a restart would apply the same network again.
    systemd.services.netif-guard-retry = {
      description = "netif: prove the network again after a fault outside, recover a killed transaction";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.applyCommand} --retry";
      };
    };
    systemd.timers.netif-guard-retry = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitInactiveSec = "2min";
        AccuracySec = "10s";
      };
    };
    assertions = [
      {
        # DP-N10
        assertion = lib.all (dev: cfg.links.${dev}.guardRole != "exempt") knownDeployLinks;
        message = "netif: the link the machine is deployed over (${lib.concatStringsSep ", " knownDeployLinks}, it holds the deploy target ${toString targetAddress}) cannot have guardRole = \"exempt\": the lockout guard always proves the deploy link (DP-N10)";
      }
    ];
    warnings =
      lib.optional (guard.replaces != null)
      "netif: 'clanServices.netif.guard.replaces' is set. It lets one unproven network configuration replace ${guard.replaces}. Remove it after that deploy ('netif-guard status' shows whether it is used up) (N51)"
      # E8 (N49): a guard with nothing to test always passes.
      ++ lib.optional (cfg.links != {} && manifest.addresses == [] && manifest.gateways == [] && manifest.defaults == [] && manifest.leases == [] && manifest.targets == [])
      "netif: the lockout guard has nothing to test on this machine: no static address, no gateway, no DHCP or RA default on a link that is not exempt, and 'clanServices.netif.guard.targets' is empty. Add a target (the machine you deploy from), or set 'clanServices.netif.guard.enable = false' (N49)";
  };
}
