# netif's lockout guard (specs/netif.md N25, N51; specs/design-netif.md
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

  # What netif-apply tests (specs/netif.md N51; specs/design-netif.md
  # §3.1): only what netif declared. Every obligation names a netif
  # link or a declared target (I5).
  familyOf = address:
    if isV6 address
    then 6
    else 4;
  physicalNames = builtins.attrNames (
    lib.filterAttrs (_: interface: (interface.link.kind or null) == "physical") (config.networking.ifstate.settings.interfaces or {})
  );
  # A static default always; a DHCP or RA default when the machine
  # needs the link ('required'). Only required links reach here.
  defaultOf = dev: l: family: source: gateway:
    lib.optional (source == "static" || (source != null && l.required)) (
      {
        inherit dev family source;
      }
      // lib.optionalAttrs (source == "static") {inherit gateway;}
    );
  # A link with `required = false` is exempt in full: its addresses,
  # gateways, leases and defaults are not tested (N51, round 73).
  required = lib.filterAttrs (_: l: l.required) cfg.links;
  manifest = {
    version = 1;
    physical = physicalNames;
    addresses = lib.concatLists (
      lib.mapAttrsToList (dev: l: map (address: {inherit dev address;}) (l.static4 ++ l.static6)) required
    );
    gateways = lib.concatLists (
      lib.mapAttrsToList (
        dev: l:
          map (address: {
            inherit dev address;
            family = familyOf address;
          }) (lib.filter (gateway: gateway != null) [l.gateway4 l.gateway6])
      )
      required
    );
    defaults = lib.concatLists (
      lib.mapAttrsToList (
        dev: l: defaultOf dev l 4 l.defaultSource4 l.gateway4 ++ defaultOf dev l 6 l.defaultSource6 l.gateway6
      )
      required
    );
    # A DHCP lease on a required link is a path of its family only when
    # the link carries no default of netif's in that family (a second WAN
    # whose default lives in its own table). Where netif owns the default,
    # the default is the path: a lease without it (a stale address, a
    # server that stopped sending a router) must not prove the family.
    leases = lib.concatLists (
      lib.mapAttrsToList (
        dev: l:
          lib.optional (l.dhcp4 && l.defaultSource4 == null) {
            inherit dev;
            family = 4;
          }
          ++ lib.optional (l.dhcp6 && l.defaultSource6 == null) {
            inherit dev;
            family = 6;
          }
      )
      required
    );
    targets =
      map (
        t:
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
          };
        }
      );
    };
  };

  config = lib.mkIf (cfg.transaction && guard.enable) {
    environment.systemPackages = [cli];
    warnings =
      lib.optional (guard.replaces != null)
      "netif: 'clanServices.netif.guard.replaces' is set. It lets one unproven network configuration replace ${guard.replaces}. Remove it after that deploy ('netif-guard status' shows whether it is used up) (N51)"
      # E8 (N49): a guard with nothing to test always passes.
      ++ lib.optional (cfg.links != {} && manifest.addresses == [] && manifest.gateways == [] && manifest.defaults == [] && manifest.leases == [] && manifest.targets == [])
      "netif: the lockout guard has nothing to test on this machine: no static address, no gateway, no required DHCP or RA default, and 'clanServices.netif.guard.targets' is empty. Add a target (the machine you deploy from), or set 'clanServices.netif.guard.enable = false' (N49)";
  };
}
