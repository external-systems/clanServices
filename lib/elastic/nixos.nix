# A machine outside the inventory (specs/tailnet-services.md §9): its name
# and its secrets come from the provider at boot, never from the image.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.clanServices.elastic;
  inherit (import ./. {}) place files;
  python = pkgs.writers.writePython3 "elastic" {flakeIgnore = ["E501"];} (builtins.readFile ./elastic.py);
  settings = pkgs.writeText "elastic.json" (builtins.toJSON {
    inherit (cfg) cluster metadata userDataPath instanceIdPath;
    inherit place;
    tries = 60;
    hostname = "/proc/sys/kernel/hostname";
  });
in {
  options.clanServices.elastic = let
    inherit (lib) mkOption types;
  in {
    cluster = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The cluster this machine's image is for. Its name is this and its id at the provider. Null: the machine is no elastic worker.";
    };
    metadata = mkOption {
      type = types.str;
      default = "http://169.254.169.254/hetzner/v1";
      description = "The provider's metadata service.";
    };
    userDataPath = mkOption {
      type = types.str;
      default = "userdata";
      description = "Where the user data is, below `metadata`.";
    };
    instanceIdPath = mkOption {
      type = types.str;
      default = "metadata/instance-id";
      description = "Where the machine's own id is, below `metadata`.";
    };
    before = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "The units that need the name or a secret.";
    };
  };

  config = lib.mkIf (cfg.cluster != null) {
    # empty: NixOS writes no name, and this machine gets one at boot
    networking = {
      hostName = lib.mkForce "";
      # NixOS makes it from the name, and stops without one
      fqdn = lib.mkDefault "${cfg.cluster}.invalid";
    };
    # A power cut must not leave a worker that is Ready and runs nothing.
    # containerd unpacks an image without a sync and then notes on disk
    # that it is there; with delayed allocation the note is older than the
    # files, and they come back empty for good. Without it ext4 writes the
    # files first.
    fileSystems."/" = {config, ...}: {
      # `config`: a bare `options` would declare options here
      config.options = lib.mkIf (config.fsType == "ext4") ["nodelalloc"];
    };
    systemd.services.clan-elastic = {
      description = "The name and the secrets of this elastic worker";
      wantedBy = ["multi-user.target"];
      wants = ["network-online.target"];
      after = ["network-online.target"];
      inherit (cfg) before;
      requiredBy = cfg.before;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${python} ${settings}";
      };
    };
    assertions = [
      {
        assertion = lib.all (file: lib.hasPrefix place file) (lib.attrValues files);
        message = "elastic: a secret lies outside ${place}";
      }
    ];
  };
}
