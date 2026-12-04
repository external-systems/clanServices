# Export interface `host_service` (specs/host-services.md §8; DP-K20,
# DP-K24): what a service on a machine needs from a cluster, and offers
# to it. The app service exports; the kube services render the cluster
# side, the fabric and the host render theirs. An app service writes no
# policy and no firewall row. Every leaf has a default: the clan CLI
# deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    scrape = {
      clusters = mkOption {
        type = types.listOf types.str;
        default = [];
        description = "The cluster instances this machine scrapes.";
      };
      nodePorts = mkOption {
        type = types.listOf types.port;
        default = [];
        example = [9100];
        description = "TCP ports of the nodes' hosts this machine reads (a node exporter, Cilium's metrics): one row in every node's firewall.";
      };
      podPorts = mkOption {
        type = types.listOf types.port;
        default = [];
        description = "TCP ports of pods labelled `clan.lol/scrape=true` this machine reads directly. Empty: no pod is opened.";
      };
    };
    endpoints = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          port = mkOption {
            type = types.port;
            description = "The port the service listens on.";
          };
          protocol = mkOption {
            type = types.enum ["tcp" "udp"];
            default = "tcp";
            description = "Its protocol.";
          };
          kind = mkOption {
            type = types.enum ["host" "container"];
            default = "host";
            description = "`host`: a systemd service. `container`: a container with the host's network.";
          };
          fromClusters = mkOption {
            type = types.listOf types.str;
            default = [];
            description = "The cluster instances whose pods may reach it, from namespaces labelled `clan.lol/to-<name>=allow`.";
          };
        };
      });
      default = {};
      description = "What this machine offers to pods, by name.";
    };
  };
}
