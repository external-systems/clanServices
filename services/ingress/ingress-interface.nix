# Export interface `ingress` (specs/ingress.md §10.1): what an entry
# machine tells backends, the infra clan and other services. Every leaf
# has a default: the clan CLI deep-evaluates exports.
{lib, ...}: let
  inherit (lib) mkOption types;
  strings = description:
    mkOption {
      type = types.listOf types.str;
      default = [];
      inherit description;
    };
  target = types.submodule {
    options = {
      kind = mkOption {
        type = types.enum ["node" "address"];
        default = "address";
        description = "`node`: the entry machine's own address. `address`: one written in the settings.";
      };
      address = mkOption {
        type = types.str;
        default = "";
        description = "The address, without a prefix length.";
      };
    };
  };
in {
  options = {
    schemaVersion = mkOption {
      type = types.int;
      default = 1;
      description = "Schema version of this export.";
    };
    instance = mkOption {
      type = types.str;
      default = "";
      description = "The instance's name.";
    };
    standby = mkOption {
      type = types.bool;
      default = false;
      description = "The machine is a cold standby of the instance: whoever moves the addresses starts it.";
    };
    healthPort = mkOption {
      type = types.port;
      default = 0;
      description = "Where the instance answers `/ping`: on loopback, and for the machines that move its addresses.";
    };
    cluster = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The kube instance this instance reads. Null: none.";
    };
    scope = mkOption {
      type = types.enum ["namespaces" "cluster"];
      default = "namespaces";
      description = "What it reads of the cluster: the named namespaces, or every one, with Secrets of the named ones only.";
    };
    namespaces = strings "The namespaces of the cluster the instance reads Secrets in; with the scope `namespaces` also everything else.";
    gateway = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "The kube service renders the instance's Gateway.";
      };
      namespace = mkOption {
        type = types.str;
        default = "";
        description = "Where that Gateway lives.";
      };
      httpPort = mkOption {
        type = types.port;
        default = 0;
        description = "The instance's own port behind the public port 80.";
      };
      httpsPort = mkOption {
        type = types.port;
        default = 0;
        description = "The instance's own port behind the public port 443.";
      };
      annotations = mkOption {
        type = types.attrsOf types.str;
        default = {};
        description = "Annotations of the Gateway.";
      };
      listeners = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            hostname = mkOption {
              type = types.str;
              default = "";
              description = "The listener's hostname; a wildcard is allowed.";
            };
            tls = mkOption {
              type = types.enum ["terminate" "passthrough"];
              default = "terminate";
              description = "Who ends TLS: Traefik, or the backend.";
            };
            secret = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "The Secret with the certificate, in the Gateway's namespace.";
            };
            certificate = mkOption {
              type = types.enum ["cluster" "var"];
              default = "cluster";
              description = "Who writes that Secret: somebody in the cluster, or the kube service from a clan var.";
            };
            ownPort = mkOption {
              type = types.port;
              default = 0;
              description = "The instance's own port behind the public port 443.";
            };
          };
        });
        default = {};
        description = "The Gateway's TLS listeners.";
      };
      reservedPorts = mkOption {
        type = types.listOf types.port;
        default = [];
        description = "The instance's own ports a TCP or UDP listener may not take: the two of HTTP, and those of host services.";
      };
    };
    clientCa = mkOption {
      type = types.str;
      default = "";
      description = "The CA certificates (PEM) every client of the instance is checked against. Empty: no client certificate is asked for.";
    };
    dnsTokenSecret = mkOption {
      type = types.nullOr (types.submodule {
        options = lib.genAttrs ["namespace" "name" "key"] (part:
          mkOption {
            type = types.str;
            default = "";
            description = "The Secret's ${part}.";
          });
      });
      default = null;
      description = "The Secret with the DNS token of cert-manager's challenge, which the kube service writes from a clan var. Null: none.";
    };
    providers = lib.genAttrs ["crd" "ingress"] (provider:
      mkOption {
        type = types.bool;
        default = false;
        description = "The instance reads ${
          if provider == "crd"
          then "Traefik's own objects"
          else "Kubernetes Ingress objects"
        } of the cluster.";
      });
    sites = {
      hostnames = strings "The hostnames of the entry machine's own sites: no object of the cluster may take one.";
      freeEntryPoints = {
        tcp = strings "The TCP entry points no host service uses.";
        udp = strings "The UDP entry points no host service uses.";
      };
    };
    tags = strings "What a backend may name instead of the instance.";
    hostnames = strings "Every hostname the instance serves: its own setting and its host backends', sorted.";
    behind = {
      instance = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "The instance on the same machine that hands this one's hostnames on. Null: none.";
      };
      hostnames = strings "The hostnames it hands on.";
      port = mkOption {
        type = types.port;
        default = 0;
        description = "This instance's own HTTPS port, dialled on loopback with the PROXY protocol.";
      };
    };
    dns = {
      zones = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            names = strings "Record names in the zone; `@` is the apex.";
            proxied = mkOption {
              type = types.bool;
              default = false;
              description = "The records go through the DNS provider's proxy.";
            };
          };
        });
        default = {};
        description = "The records of the infrastructure (D204). An infra clan writes them; `ingress` never does.";
      };
      targets = {
        ipv4 = mkOption {
          type = types.listOf target;
          default = [];
          description = "The A records' addresses on this machine.";
        };
        ipv6 = mkOption {
          type = types.listOf target;
          default = [];
          description = "The AAAA records' addresses on this machine.";
        };
      };
    };
  };
}
