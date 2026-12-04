# Modes (specs/netif.md N3, N24). A machine has one or more modes; each
# has exactly one network manager. The mode `default` is the parent
# configuration; every other mode is a NixOS specialisation, picked in
# the boot menu. Nothing switches modes at run time.
#
# The `modes` clan service fills `clanServices.networking.modes`. Every
# other module reads the read-only `clanServices.networking.mode`.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.clanServices.networking;
  manager = types.enum [
    "ifstate"
    "networkmanager"
  ];
in {
  key = "clanServices:lib/modes.nix";

  options.clanServices.networking = {
    modes = mkOption {
      default = {};
      example = {
        default.manager = "networkmanager";
        developer.manager = "ifstate";
      };
      description = ''
        The machine's modes and the network manager of each. 'default'
        is the parent configuration; a machine with no entry has the
        one mode 'default' with IfState. Set by the 'modes' clan
        service.
      '';
      type = types.attrsOf (
        types.submodule {
          options.manager = mkOption {
            type = manager;
            description = "The one network manager of this mode.";
          };
        }
      );
    };
    # A read-only option cannot differ between the parent and a
    # specialisation, so each specialisation sets this one instead.
    currentMode = mkOption {
      type = types.str;
      default = "default";
      internal = true;
      description = "The mode this configuration is. Set only by this module, in each specialisation.";
    };
    mode = mkOption {
      readOnly = true;
      description = "The mode this configuration is and its network manager. Modules gate on it; nothing else defines specialisations for networking purposes.";
      type = types.submodule {
        options = {
          name = mkOption {type = types.str;};
          manager = mkOption {type = manager;};
        };
      };
    };
  };

  config = {
    clanServices.networking.mode = {
      name = cfg.currentMode;
      manager = cfg.modes.${cfg.currentMode}.manager or "ifstate";
    };

    # One manager per boot (specs/netif.md N52, I12). The mode this boot
    # started in is written once: tmpfiles `f` never overwrites a file,
    # so a switch keeps it. A switch into a configuration of another mode
    # is refused before any unit is touched; `boot` is allowed, modes
    # change by reboot (N3). Without this a plain deploy to a machine
    # booted in its NetworkManager mode would bring up IfState live
    # beside NetworkManager.
    systemd.tmpfiles.rules = [
      "d /run/netif 0755 root root -"
      "f /run/netif/mode 0644 root root - ${cfg.currentMode}"
      "f /run/netif/manager 0644 root root - ${config.clanServices.networking.mode.manager}"
    ];
    system.preSwitchChecks.netif-mode = ''
      booted=$(cat /run/netif/mode 2>/dev/null || echo ${lib.escapeShellArg cfg.currentMode})
      manager=$(cat /run/netif/manager 2>/dev/null || echo ${lib.escapeShellArg config.clanServices.networking.mode.manager})
      if [ "$2" != boot ] && [ "$booted" != ${lib.escapeShellArg cfg.currentMode} ]; then
        echo "netif: this machine is booted in mode '$booted' and the new configuration is mode '${cfg.currentMode}'. Modes change by reboot only (specs/netif.md N3, N52). Use 'boot' and reboot, or switch to the configuration of mode '$booted'." >&2
        exit 1
      fi
      # DP-N9: the same mode name with another manager is a manager
      # change too (a mode's `manager` was edited): never live.
      if [ "$2" != boot ] && [ "$manager" != ${lib.escapeShellArg config.clanServices.networking.mode.manager} ]; then
        echo "netif: this boot runs the network manager '$manager' and the new configuration of mode '${cfg.currentMode}' uses '${config.clanServices.networking.mode.manager}'. One manager per boot (specs/netif.md N52, DP-N9): use 'boot' and reboot" >&2
        exit 1
      fi
    '';

    # A specialisation inherits the parent's modules and NixOS clears its
    # own specialisation set, so nothing nests.
    specialisation = lib.mkIf (cfg.currentMode == "default") (
      lib.mapAttrs (name: _: {configuration.clanServices.networking.currentMode = name;}) (
        removeAttrs cfg.modes ["default"]
      )
    );
  };
}
