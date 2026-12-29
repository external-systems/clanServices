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
      tag = mkOption {
        type = types.nullOr (types.strMatching "tag:[a-z][a-z0-9-]*");
        default = null;
        example = "tag:monitoring-server";
        description = "The tag this machine carries on the clan's tailnet: a cluster there knows its scrapers by it. null: the machine is known by its fabric address.";
      };
      hostPorts = mkOption {
        type = types.listOf types.port;
        default = [];
        example = [9100];
        description = "TCP ports on the host network of the nodes this machine reads (a node exporter, Cilium's metrics): one row in every node's firewall. A scraper reads no pod: pods push (specs/host-services.md §3).";
      };
      kubeMetrics = mkOption {
        type = types.bool;
        default = false;
        description = "This machine reads the kubelet's and the API server's metrics with a metrics-only client certificate (user `clan-monitoring`, specs/host-services.md §9.5): the cluster renders the role, and rows for the kubelet port on every node and the API port on every server.";
      };
    };
    endpoints = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          port = mkOption {
            type = types.port;
            description = "The port the service listens on (a systemd service, or a container with the host's network).";
          };
          protocol = mkOption {
            type = types.enum ["tcp" "udp"];
            default = "tcp";
            description = "The port's protocol: the firewall rows (node and fabric) and the cluster's egress guard open and close this protocol only.";
          };
          address = mkOption {
            type = types.nullOr (types.submodule {
              options = lib.genAttrs ["ipv4" "ipv6"] (family:
                mkOption {
                  type = types.str;
                  description = "The ${family} address.";
                });
            });
            default = null;
            description = "The addresses it listens on, when it is no fabric member: the machine announces them on the clan's tailnet. null: its fabric addresses.";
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
