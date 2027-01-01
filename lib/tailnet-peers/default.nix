# tailnet-peers: a machine finds the machines it works with by their tag,
# at run time (specs/tailnet-services.md §3.2, D271). Headscale assigns the
# addresses, so Nix cannot know them, and a new server or entry needs no
# deploy on the others.
#
# A service names a query. The daemon asks this machine's tailscaled,
# writes /run/tailnet-peers/<name>.json and runs the query's command when
# the file changes. `tailnet-peers.service` is started once every query
# has an answer and its command has succeeded: order a unit after it that
# needs the file.
{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.clanServices.tailnetPeers;
  program = pkgs.writers.writePython3 "tailnet-peers" {flakeIgnore = ["E501"];} (builtins.readFile ./tailnet-peers.py);
  settings = pkgs.writeText "tailnet-peers.json" (builtins.toJSON {
    socket = "/run/tailscale/tailscaled.sock";
    state = "/var/lib/tailnet-peers";
    runtime = "/run/tailnet-peers";
    resync = 60;
    retry = 5;
    queries = lib.mapAttrs (_: query: {inherit (query) tags users run required details;}) cfg.queries;
  });
in {
  options.clanServices.tailnetPeers.queries = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        tags = mkOption {
          type = types.listOf (types.strMatching "tag:[a-z][a-z0-9-]*");
          default = [];
          example = ["tag:prod-server"];
          description = "Peers with one of these tags. This machine itself is never one.";
        };
        users = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["ann"];
          description = "Peers without a tag that belong to one of these Headscale users. Here an empty answer counts: a person's last device that is gone leaves the file.";
        };
        run = mkOption {
          type = types.nullOr types.path;
          default = null;
          description = "A program run as root with the path of the file, after a start and when the file changes; again every 5 seconds until it succeeds. It must change nothing when nothing changed.";
        };
        details = mkOption {
          type = types.bool;
          default = false;
          description = "Write each machine's name in the tailnet and its tags too. A machine chooses its name: use it as a label, never to decide.";
        };
        required = mkOption {
          type = types.bool;
          default = true;
          description = "Whether `tailnet-peers.service`, and what is ordered after it, waits for this query. False: the command still runs and is tried again, and nothing waits for it.";
        };
      };
    });
    default = {};
    description = "What to keep in /run/tailnet-peers/<name>.json: this machine's tailnet addresses and those of the peers. The policy must let this machine see them.";
  };

  config = lib.mkIf (cfg.queries != {}) {
    assertions = [
      {
        assertion = config.services.tailscale.enable;
        message = "tailnet-peers: this machine is not in a tailnet; give it the role client of a headscale instance";
      }
      {
        assertion = lib.all (query: query.tags != [] || query.users != []) (lib.attrValues cfg.queries);
        message = "tailnet-peers: a query names neither `tags` nor `users`";
      }
    ];

    systemd.services.tailnet-peers = {
      description = "Peers of the tailnet by tag";
      wantedBy = ["multi-user.target"];
      wants = ["tailscaled.service"];
      # not bound to it: a restart of tailscaled changes nothing here
      after = ["tailscaled.service"];
      serviceConfig = {
        Type = "notify";
        ExecStart = "${program} ${settings}";
        StateDirectory = "tailnet-peers";
        RuntimeDirectory = "tailnet-peers";
        # the file stands while the daemon restarts
        RuntimeDirectoryPreserve = true;
        Restart = "always";
        RestartSec = "2s";
        # a machine that has not joined yet waits here
        TimeoutStartSec = "infinity";
      };
    };
  };
}
