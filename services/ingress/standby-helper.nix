# `ingress-standby`: a machine's cold instances, by name (D217, D219).
#
#   ingress-standby serve|rest|status <instance>
#
# Root starts and stops the unit itself. Anybody else in the group
# `ingress-standby` (the mover of `floating-ip`, a dynamic user) asks a
# helper over a socket, which knows two words and this machine's cold
# instances, and nothing else.
{instances}: {
  lib,
  pkgs,
  ...
}: let
  socket = "/run/ingress-standby.sock";
  known = lib.concatStringsSep "|" instances;
  act = ''
    act() {
      case "$2" in
        ${known}) ;;
        *) echo "no cold instance '$2' on this machine" >&2; return 2 ;;
      esac
      case "$1" in
        serve) systemctl start "ingress-$2-serve.service" ;;
        rest) systemctl stop "ingress-$2-serve.service" ;;
        *) echo "serve or rest" >&2; return 2 ;;
      esac
    }
  '';
  helper = pkgs.writeShellApplication {
    name = "ingress-standby-helper";
    runtimeInputs = [pkgs.systemd];
    text = ''
      ${act}
      read -r -t 5 verb instance
      if act "$verb" "$instance" 2>&1; then echo ok; else echo failed; fi
    '';
  };
  client = pkgs.writeShellApplication {
    name = "ingress-standby";
    runtimeInputs = [pkgs.systemd pkgs.socat pkgs.coreutils];
    text = ''
      ${act}
      if [ $# != 2 ]; then
        echo "ingress-standby serve|rest|status <instance> (${known})" >&2
        exit 2
      fi
      state="$(systemctl is-active "ingress-$2-serve.service" || true)"
      case "$1 $state" in
        "status "*) echo "$state"; exit 0 ;;
        "serve active" | "rest inactive") exit 0 ;;
      esac
      if [ "$(id -u)" = 0 ]; then
        act "$1" "$2"
        exit
      fi
      answer="$(echo "$1 $2" | socat -t60 - UNIX-CONNECT:${socket})"
      [ "''${answer##*$'\n'}" = ok ] || { echo "$answer" >&2; exit 1; }
    '';
  };
in {
  environment.systemPackages = [client];
  users.groups.ingress-standby = {};
  systemd = {
    sockets.ingress-standby = {
      description = "Who may start and stop this machine's cold ingress instances";
      wantedBy = ["sockets.target"];
      socketConfig = {
        ListenStream = socket;
        SocketGroup = "ingress-standby";
        SocketMode = "0660";
        Accept = true;
        MaxConnections = 8;
      };
    };
    services."ingress-standby@" = {
      description = "Start or stop a cold ingress instance";
      serviceConfig = {
        ExecStart = lib.getExe helper;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        CapabilityBoundingSet = "";
        NoNewPrivileges = true;
        PrivateNetwork = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = ["AF_UNIX"];
      };
      unitConfig.CollectMode = "inactive-or-failed";
    };
  };
}
