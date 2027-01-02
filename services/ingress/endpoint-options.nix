# One endpoint of a host backend (specs/ingress.md §7.1): the export
# `ingress_backend` and the role `backend` have the same fields.
{lib}: let
  inherit (lib) mkOption types;
in {
  options = {
    hostnames = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["hs.example.com"];
      description = "The names routed to this backend. Empty with protocol `tcp` or `udp` only.";
    };
    path = mkOption {
      type = types.strMatching "/.*";
      default = "/";
      example = "/apks/";
      description = "A path prefix of the site. Endpoints share a hostname when their paths differ; the longest wins.";
    };
    port = mkOption {
      type = types.ints.between 0 65535;
      default = 0;
      description = "Where the service listens. 0 is unset: an evaluation error of the instance.";
    };
    address = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "192.0.2.10";
      description = "The address an entry machine dials. Null: loopback on the entry machine itself, else the backend machine's address on `network`.";
    };
    network = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "home";
      description = "The network the entry machines reach it over, by the name of its instance: a LAN or a VPN. Null: the LAN both are in, else the one VPN; several of a kind are an evaluation error.";
    };
    protocol = mkOption {
      type = types.enum ["http" "https" "h2c" "tcp" "udp"];
      default = "http";
      description = "How Traefik speaks to the service.";
    };
    tls = mkOption {
      type = types.enum ["terminate" "passthrough"];
      default = "terminate";
      description = "`passthrough`: the service holds its own certificate and is found by its hostname in the TLS handshake.";
    };
    healthPath = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/health";
      description = "An HTTP path Traefik asks; an unhealthy server gets no request. Null: no check.";
    };
    readTimeout = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 1800;
      description = "Seconds a whole request may take to arrive (a large upload). Longer than the instance's `limits.timeouts.read` is an evaluation error: Traefik has this limit per entry point, not per site.";
    };
    middlewares = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["login"];
      description = "Middlewares of the instance (`middlewares.<name>`) a request passes, in this order. Never a Kubernetes object (D213).";
    };
    failedLogin = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          path = mkOption {
            type = types.strMatching "/[A-Za-z0-9/_.-]+";
            example = "/web/login";
            description = "What the path of the login's request contains.";
          };
          status = mkOption {
            type = types.ints.between 200 599;
            example = 200;
            description = "What the site answers a wrong password with, and never a right one.";
          };
        };
      });
      default = null;
      description = "How a failed login of this site looks in the access log: a POST to `path` answered with `status`. CrowdSec bans who keeps failing (specs/ingress.md §9). A failure answered with 401 or 403 is counted without it. Protocol `http`, `https` and `h2c` only.";
    };
    instance = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "The `ingress` instance that fronts it. Exactly one of `instance` and `tag`.";
    };
    tag = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "A tag an `ingress` instance carries, instead of its name.";
    };
    proxyProtocol = mkOption {
      type = types.nullOr (types.enum [1 2]);
      default = null;
      description = "Tell the service the client's address with the PROXY protocol, in this version. For `tcp` and `tls = \"passthrough\"`, where the service else sees the entry machine as the sender. The service must expect it, from the entry machines only.";
    };
    entryPoint = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Protocol `tcp` or `udp`: the entry point of the instance it takes, alone.";
    };
  };
}
