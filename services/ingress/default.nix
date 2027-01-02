# The `ingress` clan service (specs/ingress.md; D182 to D214): the public
# front door on entry machines, whole without Kubernetes (D208).
#
# Built (its build plan, §15): Traefik in front of host services, and of
# the Gateway API objects of one cluster. The options of a later step come with that step, so no option
# here is without effect by surprise.
#
# Roles:
#   entry    a machine that takes the instance's public traffic: one
#            Traefik process per instance (traefik.nix), and the nftables
#            table `ingress-<instance>` that redirects the instance's
#            public addresses and ports to that process's own ports
#   backend  a machine whose endpoints entry machines elsewhere dial: it
#            opens their ports for those machines only, and names
#            endpoints that no clan service exports
#   reader   a machine outside a cluster whose CrowdSec engine reads the
#            access logs of proxies in it, through the Kubernetes API
#   bouncer  a machine that drops who is banned, and runs no engine
{
  clanLib,
  # system -> the Traefik package, and CrowdSec's rules (org-pkgs' pins)
  traefikFor,
  rulesFor,
  # name -> {ipv4, ipv6}: the range sets org-pkgs pins
  ipSets,
  # system -> CrowdSec's plugin for Traefik
  pluginFor,
  ...
}: {
  directory,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  ip = import ../../lib/ip.nix {inherit lib;};
  cidr = import ../../lib/kube-cluster/cidr.nix {inherit lib;};
  isV6 = lib.hasInfix ":";
  plain = address: builtins.head (lib.splitString "/" address);
  # one spelling per address, so two spellings compare equal
  canonical = address:
    if isV6 address
    then ip.normalizeIpv6 address
    else if ip.isIpv4 address
    then address
    else null;
  duplicates = list: lib.attrNames (lib.filterAttrs (_: found: builtins.length found > 1) (lib.groupBy (x: x) list));
  quoted = lib.concatMapStringsSep ", " (x: "'${x}'");
  traefik = import ./traefik.nix {inherit lib;};
  networks = import ./networks.nix {inherit clanLib lib;};
  apiFront = import ./api-front.nix {inherit lib;};
  identity = import ../../lib/ingress-identity.nix;
  # nftables' anonymous set
  set = list: "{ ${lib.concatMapStringsSep ", " toString list} }";
  # `set:<name>` beside addresses and networks
  setOf = lib.removePrefix "set:";
  isSet = lib.hasPrefix "set:";
  isSource = s:
    if isSet s
    then ipSets ? ${setOf s}
    else ip.isLiteral s || ip.isCidr s;
  ranges = list:
    lib.unique (lib.concatMap (s:
      if isSet s
      then ipSets.${setOf s}.ipv4 ++ ipSets.${setOf s}.ipv6
      else [s]) (builtins.filter isSource list));
  isLayer4 = endpoint: lib.elem endpoint.protocol ["tcp" "udp"];

  # What an instance knows of a cluster, by the kube service's exports.
  clusterOf = exports: cluster: rec {
    facts =
      lib.findFirst (_: true) null
      (map (value: value.kube_cluster) (builtins.filter (value: (value.kube_cluster or null) != null)
          (builtins.attrValues (clanLib.selectExports (scope: scope.instanceName == cluster) exports))));
    apiServers =
      lib.mapAttrsToList (name: member: {
        inherit name;
        address = member.ipv4;
        port = facts.apiPort;
      }) (lib.filterAttrs (_: member: member.server && member.ipv4 != null) (
        if facts == null
        then {}
        else facts.members
      ));
    ca = clanLib.getPublicValue {
      generator = "kube-haproxy-${toString cluster}";
      file = "kubeapi-ca.crt";
      flake = directory;
      default = "";
    };
  };

  # The key of an instance's plugin at the Local API: held by both.
  pluginGenerator = machineName: instance: "ingress-crowdsec-plugin-${machineName}-${instance}";

  # The machine's own address in one family: the one on the link with
  # the default route, as netif exports it. null: none, or by DHCP.
  nodeAddress = exports: machineName: v6: let
    links = lib.concatMap (value: builtins.attrValues (value.netif.links or {})) (
      builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == machineName) exports)
    );
    public = builtins.filter (link: link.gatewayInMain) links;
    found = builtins.filter (a: isV6 a == v6 && !lib.hasPrefix "fe80:" (lib.toLower a)) (lib.concatMap (link: link.addresses) public);
  in
    if found == []
    then null
    else plain (builtins.head found);

  # Every endpoint any service of the clan exports, with its machine.
  allEndpoints = exports:
    lib.concatLists (lib.mapAttrsToList (key: value:
      lib.mapAttrsToList (name: endpoint:
        endpoint
        // {
          inherit name;
          inherit (value.ingress_backend) opensPorts byTag;
          machine = (clanLib.parseScope key).machineName;
        })
      (value.ingress_backend.endpoints or {})) (clanLib.selectExports (_: true) exports));

  # The addresses a machine is dialled at from another one, and dials
  # from, on a LAN they share.
  transportAddresses = exports: machineName:
    builtins.filter (address: address != null) (
      lib.concatMap (value: [(value.node_transport.ipv4 or null) (value.node_transport.ipv6 or null)])
      (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machineName) exports))
    );
  transportAddress = exports: machineName: lib.findFirst (_: true) null (transportAddresses exports machineName);

  # A machine that others reach over the clan's tailnet only (D294): its
  # addresses are known at run time, so it is found by its tag.
  tailnetLink = "tailscale0";
  onTailnet = exports: machineName:
    transportAddresses exports machineName
    == []
    && lib.any (value: (value.private_network.interface or "") == tailnetLink)
    (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machineName) exports));
  tailnetRanges = builtins.attrValues (import ../../lib/kube-cluster {inherit lib;}).tailnet.ranges;
  apiTagOf = machineName: "tag:crowdsec-api-${machineName}";
  apiUserTagOf = machineName: "tag:crowdsec-user-${machineName}";
  logsTagOf = instance: "tag:ingress-logs-${instance}";
  # What a machine is to CrowdSec on the tailnet, by its role here: the
  # Local API others use, or one of its users.
  crowdsecTailnet = {
    exports,
    roles,
    machineName,
    localApi,
  }: let
    named = role: s:
      if role == "entry"
      then
        if s.crowdsec.enable
        then s.crowdsec.localApi
        else null
      else s.localApi;
    users =
      lib.concatMap (role:
        builtins.attrNames (lib.filterAttrs (name: m: name != machineName && named role m.settings == machineName) (roles.${role}.machines or {})))
      ["entry" "reader" "bouncer"];
    serves = users != [] && onTailnet exports machineName;
    uses = localApi != null && localApi != machineName && onTailnet exports localApi;
  in {
    tags = lib.optional serves (apiTagOf machineName) ++ lib.optional uses (apiUserTagOf localApi);
    grants = lib.optional serves {
      src = [(apiUserTagOf machineName)];
      dst = [(apiTagOf machineName)];
      ip = ["tcp:17990"];
    };
  };
in {
  _class = "clan.service";
  manifest = {
    name = "ingress";
    description = "The public front door on entry machines, for host services with or without a cluster. In development: host services only";
    categories = ["Network"];
    readme = builtins.readFile ./README.md;
    exports = {
      inputs = ["netif" "node_transport" "private_network" "ingress_backend" "kube_cluster" "floating_ip"];
      out = ["ingress" "ingress_backend" "ingress_logs" "tailnet"];
    };
  };

  roles.entry = {
    description = "A machine that takes the instance's public traffic";
    interface.options = {
      addresses = lib.genAttrs ["ipv4" "ipv6"] (family:
        mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["node"];
          description = "Public ${
            if family == "ipv4"
            then "IPv4"
            else "IPv6"
          } addresses: `node` (the machine's own, on netif's link with the default route) or an address. Both families empty: every address of the machine, for the only instance on it.";
        });
      hostFirewall.sshSources = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = ["203.0.113.7" "2001:db8:a::/48"];
        description = "Who may open SSH to this machine beside private networks: addresses and networks. Everybody else is dropped, whatever else opens the port. Null: left to the machine's own firewall. The lists of a machine's instances are added up. A wrong list locks you out.";
      };
      entryPoints = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            port = mkOption {
              type = types.port;
              description = "The public port.";
            };
            protocol = mkOption {
              type = types.enum ["tcp" "udp"];
              default = "tcp";
              description = "The port's protocol.";
            };
            addresses = mkOption {
              type = types.nullOr (types.listOf types.str);
              default = null;
              description = "The instance's addresses this entry point listens on, written as in `addresses`. Null: all. Two entry points may have one port on different addresses (specs/ingress.md §8).";
            };
            idle = mkOption {
              type = types.ints.positive;
              default = 30;
              description = "UDP: seconds without a packet from either side after which a client's session ends. A later packet of the server is lost; one of the client opens a new session, from another port to the server. Traefik's own default is 3.";
            };
          };
        });
        default = {};
        example = {
          postgres.port = 5432;
        };
        description = "Layer-4 entry points beside HTTP (80) and HTTPS (443), which every instance has.";
      };
      cluster = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "prod";
        description = "The kube service instance whose Gateway API objects this instance serves. Null: host backends only. One instance reads one cluster, never two (D208).";
      };
      behind = {
        instance = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "front";
          description = "Another instance on the same machines that hands this one's hostnames on, for clusters that share one public address: it passes TLS through by hostname, with the client's address, and this instance ends TLS. With it both families of `addresses` may be empty. Ports 80 and 443 only, no HTTP/3.";
        };
        hostnames = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["*.apps.example.com"];
          description = "Hostnames handed on beside those of the listeners, the host sites and the dashboard: names only an IngressRoute or a Gateway of your own has.";
        };
      };
      scope = {
        kind = mkOption {
          type = types.enum ["namespaces" "cluster"];
          default = "namespaces";
          description = "With a `cluster`: what the instance reads of it. `namespaces`: `scope.namespaces` and nothing else, so a new one needs a deploy. `cluster`: routes and Services of every namespace, for new domains, namespaces and routes from GitOps with no deploy. A namespace joins by the label `clan.lol/ingress-<instance>=allow`, and a ListenerSet adds a domain. Secrets are read in `scope.namespaces` only.";
        };
        namespaces = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["web"];
          description = "The namespaces whose Secrets the instance reads: where its Gateway and the certificates live. With the kind `namespaces` also the only ones it reads at all, and whose pods it reaches. The kube service makes and labels them.";
        };
      };
      providers = {
        crd.enable = mkOption {
          type = types.bool;
          default = true;
          description = "With a `cluster`: Traefik's own objects of the namespaces, with the instance's class: IngressRoute, IngressRouteTCP, IngressRouteUDP, Middleware, TLSOption. Also what an HTTPRoute needs to use a middleware.";
        };
      };
      gateway = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "With a `cluster`: the kube service renders the instance's one Gateway, `ingress-<instance>`. False: whoever owns the sites writes it, on the instance's own ports.";
        };
        namespace = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Where that Gateway and its certificates live. Null: the first of `scope.namespaces`.";
        };
        annotations = mkOption {
          type = types.attrsOf types.str;
          default = {};
          example = {"cert-manager.io/cluster-issuer" = "letsencrypt";};
          description = "Annotations of that Gateway, for the controllers of the cluster that read them. With cert-manager's, it makes the certificate of EVERY listener that ends TLS.";
        };
        statusAddress = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "front.example.com";
          description = "A hostname with the A and AAAA records of the instance's addresses, which Traefik writes into the status of every Gateway it serves. external-dns then makes a CNAME to it for each route. Not an address: Traefik takes one only, so one family. Null: the status names nothing, and external-dns makes no record.";
        };
        listeners = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              hostname = mkOption {
                type = types.str;
                example = "*.example.com";
                description = "The listener's hostname; a wildcard is allowed.";
              };
              tls = mkOption {
                type = types.enum ["terminate" "passthrough"];
                default = "terminate";
                description = "`passthrough`: a TLSRoute hands the connection to the pod that holds the certificate.";
              };
              secret = mkOption {
                type = types.nullOr types.str;
                default = null;
                description = "With `terminate`: the Secret that holds the certificate, in the Gateway's namespace. With `certificate = \"var\"` its default is `ingress-<instance>-<listener>`.";
              };
              certificate = mkOption {
                type = types.enum ["cluster" "var"];
                default = "cluster";
                description = "Who writes that Secret. `cluster`: cert-manager, or whoever owns the sites. `var`: the kube service, from a clan var; a host site with the source `var` and the same name uses the same one.";
              };
            };
          });
          default = {};
          example = {
            wild = {
              hostname = "*.example.com";
              secret = "wildcard-tls";
            };
          };
          description = "The Gateway's TLS listeners on port 443. The plain HTTP one is always there.";
        };
      };
      sources = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["set:cloudflare"];
        description = "Who may reach the instance's public addresses, on every entry point: addresses, networks, or `set:<name>`, a range set pinned in external-systems/pkgs (${lib.concatMapStringsSep ", " (name: "`${name}`") (builtins.attrNames ipSets)}). Checked in the firewall. A family with no entry here is closed. Empty: anyone.";
      };
      trustedProxies = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["set:cloudflare"];
        description = "The proxies in front of the instance, written as in `sources`, whose `X-Forwarded-For` and `X-Forwarded-Proto` are believed: the client is the last address in it, for the access log, bans, `limits.rate` and `dashboard.sources`. One proxy in a row, which appends the client's address, as a CDN does. Every other forwarded header is dropped. Empty: nobody's.";
      };
      clientAuth = {
        mode = mkOption {
          type = types.enum ["off" "require"];
          default = "off";
          description = "`require`: a client without a certificate of `ca` gets no TLS connection, on any HTTPS site of the instance, the cluster's included (mutual TLS). TLS passthrough is then refused. Layer-4 entry points have `sources` only.";
        };
        ca = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "The CA certificates clients are checked against (PEM text, no secret). For a CDN: the CA of your zone's own client certificate. The CDN's shared one lets every customer of the CDN in (D205).";
        };
      };
      http3.enable = mkOption {
        type = types.bool;
        default = true;
        description = "HTTP/3 on UDP port 443. A CDN does not speak it to an origin.";
      };
      tags = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["public"];
        description = "Names a backend may ask for instead of the instance's name.";
      };
      dns.zones = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            names = mkOption {
              type = types.listOf types.str;
              default = ["*" "@"];
              description = "Record names; `@` is the apex, which a wildcard does not cover.";
            };
            proxied = mkOption {
              type = types.bool;
              default = false;
              description = "The records go through the DNS provider's proxy.";
            };
          };
        });
        default = {};
        description = "Zones whose records point at the instance. Exported only: an infra clan writes them (D204).";
      };
      acme = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            email = mkOption {
              type = types.str;
              description = "The ACME account's contact.";
            };
            server = mkOption {
              type = types.str;
              default = "https://acme-v02.api.letsencrypt.org/directory";
              description = "The issuer's directory.";
            };
            challenge = mkOption {
              type = types.nullOr (types.enum ["http" "tls-alpn" "dns"]);
              default = null;
              description = "Where the issuer checks. `http`: port 80, no DNS token; not with a `cluster`, whose cert-manager uses the same path. `tls-alpn`: port 443, no DNS token; a name that fails is ordered again and again until the issuer's limit (D258). `dns`: for a wildcard. Null: `tls-alpn` with a `cluster`, else `http`.";
            };
            dnsProvider = mkOption {
              type = types.nullOr types.str;
              default = null;
              example = "cloudflare";
              description = "Traefik's name of the DNS provider, with `dns`.";
            };
          };
        });
        default = null;
        description = "Traefik's own ACME client on each entry machine. Null: none.";
      };
      certificates = {
        default = mkOption {
          type = types.enum ["acme" "var"];
          default = "acme";
          description = "Where a hostname's certificate comes from: `acme`, or `var`, a clan var.";
        };
        names = mkOption {
          type = types.attrsOf (types.enum ["acme" "var"]);
          default = {};
          example = {"*.example.com" = "var";};
          description = "The source for one hostname or one wildcard, instead of the default. An exact name wins over a wildcard.";
        };
      };
      dnsTokenSecret = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            namespace = mkOption {
              type = types.str;
              default = "cert-manager";
              description = "Its namespace. A ClusterIssuer reads Secrets in cert-manager's own.";
            };
            name = mkOption {
              type = types.str;
              default = "ingress-dns-token";
              description = "Its name, as the issuer's solver names it.";
            };
            key = mkOption {
              type = types.str;
              default = "token";
              description = "The key that holds the token.";
            };
          };
        });
        default = null;
        example = {};
        description = "With a `cluster`: the kube service writes the DNS token of cert-manager's challenge into this Secret, from a prompted clan var that only the cluster's first server gets. Null: whoever installs cert-manager brings it.";
      };
      middlewares = mkOption {
        type = types.attrsOf (types.attrsOf types.anything);
        default = {};
        example = {
          security.headers.stsSeconds = 31536000;
          login.basicAuth.usersFile = "/run/credentials/ingress-public.service/admins";
        };
        description = "Traefik middlewares by name, each as Traefik's file provider writes it: https://doc.traefik.io/traefik/reference/routing-configuration/http/middlewares/overview/. An endpoint names the ones it wants.";
      };
      middlewareSecrets = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["admins"];
        description = "Secret files a middleware reads. Each is a prompted clan var, and the file `/run/credentials/ingress-<instance>.service/<name>`.";
      };
      logins = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            user = mkOption {
              type = types.strMatching "[A-Za-z0-9._-]+";
              default = "admin";
              description = "The user name.";
            };
            prompt = mkOption {
              type = types.bool;
              default = false;
              description = "Ask for the password when the var is generated; an empty answer generates one. False: generated.";
            };
          };
        });
        default = {};
        example = {admin = {};};
        description = "Password middlewares, made whole by the service: `logins.admin` is the middleware `admin`. The password is a clan var that is never deployed (`clan vars get <machine> ingress-<instance>-login-<name>/password`); the entry machines get its bcrypt hash only. The backend does not see the password.";
      };
      dashboard = {
        enable = lib.mkEnableOption "Traefik's dashboard and API, read-only, on `dashboard.hostname`, behind `dashboard.login`. It shows the instance's whole configuration";
        hostname = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "traefik.example.com";
          description = "The dashboard's own hostname. It gets its certificate as every other name does (`certificates`).";
        };
        login = mkOption {
          type = types.str;
          default = "admin";
          description = "The login it is behind, one of `logins`. `admin` exists by itself while the dashboard is on.";
        };
        sources = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["100.64.0.0/10"];
          description = "Networks that may ask for the dashboard, checked before the password. Empty: anyone who has the password.";
        };
      };
      portBase = mkOption {
        type = types.ints.between 1024 60000;
        default = 18000;
        description = "Traefik's own ports count from here: +0 HTTP, +443 HTTPS, +90 health on loopback, +91 metrics, +92 the way to a cluster's API on loopback, +500 and on the other entry points. Never public: the firewall admits redirected packets only. Two instances on one machine need two bases.";
      };
      crowdsec = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "CrowdSec reads the access logs of the machine's instances and bans who scans or breaks in, on every port but sshd's (`ssh.enable`) and `exemptPorts`. One engine and one firewall bouncer per machine: the instances of a machine agree on this.";
        };
        localApi = mkOption {
          type = types.nullOr types.str;
          default = null;
          example = "entry-0";
          description = "The machine that holds the shared Local API: a ban on one entry machine is a ban on all that name it. Any machine with a role in this instance. Null: each machine its own. While it is away the others keep their bans and learn no new one.";
        };
        remediation = mkOption {
          type = types.enum ["firewall" "plugin"];
          default = "firewall";
          description = "Where a ban acts. `firewall`: every packet of the client is dropped. `plugin`: Traefik answers 403 on every HTTPS site of the instance, by the address `trustedProxies` report; needed behind a CDN, whose addresses are all the firewall sees. While the Local API is away the plugin keeps its bans and serves everybody else.";
        };
        never = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["198.51.100.0/24"];
          description = "Addresses and networks that are never banned. The entry machines' own and `trustedProxies` are always in it.";
        };
        neverFor = mkOption {
          type = types.attrsOf (types.listOf types.str);
          default = {};
          example = {"app.example.com" = ["198.51.100.0/24"];};
          description = "By hostname: addresses and networks whose requests to that site never count towards a ban. A ban itself has no hostname: who earns one on another site is dropped on all of them. `never` is for every site.";
        };
        community = {
          enable = mkOption {
            type = types.bool;
            default = false;
            description = "Ban the addresses of CrowdSec's community blocklist too, before they do anything here. The machine with the Local API registers at api.crowdsec.net under a random name and fetches the list every two hours: the short one (at most 3000 addresses) unless `community.share` earns the longer. While that service is away everything else works. A listed address is dropped wherever a ban is: an innocent client behind a shared address can be on it (`never` exempts one).";
          };
          share = mkOption {
            type = types.bool;
            default = false;
            description = "Report to CrowdSec whom its unmodified rules caught here: the address with its country and network, the rule and the times, never a request, a ban by hand or an address of `never`. Free accounts that report regularly get the community list (15000 addresses) in place of the short one; CrowdSec decides, and says no threshold. Needs `community.enable`.";
          };
        };
        ssh.enable = mkOption {
          type = types.bool;
          default = false;
          description = "The engine also reads the machine's sshd, and a ban, whatever it is for, closes sshd's port to the address too. Six failed logins in a short time are a ban, for four hours; a login that succeeds never counts. Put the addresses you administer from in `never`, and keep a second way in: when your address changes, failed logins from the new one ban it. Another sshd on the machine is not read; its port is one for `exemptPorts`.";
        };
        exemptPorts = lib.genAttrs ["tcp" "udp"] (protocol:
          mkOption {
            type = types.listOf types.port;
            default = [];
            example = [22998];
            description = "${lib.toUpper protocol} ports of the machine a ban leaves open, for a service that proves who its clients are. ${
              if protocol == "tcp"
              then "sshd's are open by themselves unless `ssh.enable`."
              else "Tailscale's is open by itself, so a ban does not touch the tailnet's direct paths."
            }";
          });
        location.enable = mkOption {
          type = types.bool;
          default = false;
          description = "Alerts name the country and the network (AS) of the address, from DB-IP's free database in the closure (about 130 MB; it is as old as the pinned nixpkgs). No address is sent anywhere, and no ban depends on it.";
        };
      };
      limits = {
        rate = mkOption {
          type = types.nullOr (types.submodule {
            options = {
              average = mkOption {
                type = types.ints.positive;
                example = 100;
                description = "Requests per `period`, over time.";
              };
              burst = mkOption {
                type = types.ints.positive;
                example = 200;
                description = "Requests at once, before the average counts. A page with its files is easily 50.";
              };
              period = mkOption {
                type = types.strMatching "[0-9]+(ms|s|m|h)";
                default = "1s";
                description = "The time `average` is for.";
              };
            };
          });
          default = null;
          example = {
            average = 100;
            burst = 200;
          };
          description = "What one client may ask of all HTTP sites of the instance together; more is answered with 429. A client is an IPv4 address or an IPv6 /64, the packet's source. Null: no limit. Passthrough and layer 4 are not counted.";
        };
        connections = mkOption {
          type = types.nullOr (types.submodule {
            options = {
              perSecond = mkOption {
                type = types.ints.positive;
                description = "New connections a second, over time.";
              };
              burst = mkOption {
                type = types.ints.positive;
                description = "New connections at once, before `perSecond` counts.";
              };
            };
          });
          default = null;
          example = {
            perSecond = 50;
            burst = 200;
          };
          description = "How many connections one client may open to the instance's public ports, in the firewall; more are dropped. A client is an IPv4 address or an IPv6 /64; `trustedProxies` are not counted. Null: no limit. Many people can share one IPv4 address.";
        };
        timeouts = {
          read = mkOption {
            type = types.ints.unsigned;
            default = 60;
            description = "Seconds a whole request may take to arrive, for every site of the instance; 0 is no limit. An endpoint with a longer `readTimeout` is an evaluation error.";
          };
          write = mkOption {
            type = types.ints.unsigned;
            default = 0;
            description = "Seconds an answer may take, for every site; 0 is no limit. A limit cuts long downloads and streams.";
          };
          idle = mkOption {
            type = types.ints.unsigned;
            default = 180;
            description = "Seconds a kept connection may be quiet between two requests. An upgraded one (a websocket) is not counted.";
          };
        };
      };
      metrics = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = "Prometheus metrics of this instance on `portBase` + 91, `/metrics`: by entry point and by service. On loopback only while `sources` is empty.";
        };
        sources = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["10.0.0.5"];
          description = "Addresses or networks that may scrape. The port is closed to everybody else.";
        };
      };
    };

    perInstance = {
      instanceName,
      settings,
      machine,
      roles,
      exports,
      mkExports,
      ...
    }: let
      entries = builtins.attrNames roles.entry.machines;
      resolve = v6: entry: {
        inherit entry;
        kind =
          if entry == "node"
          then "node"
          else "address";
        address =
          if entry == "node"
          then nodeAddress exports machine.name v6
          else entry;
      };
      resolved = {
        ipv4 = map (resolve false) settings.addresses.ipv4;
        ipv6 = map (resolve true) settings.addresses.ipv6;
      };
      written = settings.addresses.ipv4 ++ settings.addresses.ipv6;
      # behind another instance it needs no address of its own
      inner = settings.behind.instance != null;
      wide = written == [] && !inner;

      # --- who may come in
      restricted = settings.sources != [];
      proxies = ranges settings.trustedProxies;
      proxied = proxies != [];
      plugin = settings.crowdsec.enable && settings.crowdsec.remediation == "plugin";
      lapi =
        if settings.crowdsec.localApi == null
        then machine.name
        else settings.crowdsec.localApi;
      lapiHost =
        if lapi == machine.name
        then "127.0.0.1"
        else transportAddress exports lapi;
      pluginKey = pluginGenerator machine.name instanceName;
      # ahead of every router's own middlewares, whoever wrote the router
      atEntryPoint = lib.optional plugin "instance-bans" ++ lib.optional proxied "instance-headers" ++ lib.optionals hasCluster rated;
      mutual = settings.clientAuth.mode == "require";
      clientCa = toString settings.clientAuth.ca;
      # cert-manager may answer an issuer on port 80 (D229). Behind a CDN
      # no issuer reaches it.
      httpChallenge = hasCluster && !mutual;
      # Traefik answers its own check on that path ahead of every route, so
      # beside a cluster it uses port 443 (D258)
      challenge =
        if settings.acme == null
        then null
        else if settings.acme.challenge != null
        then settings.acme.challenge
        else if hasCluster
        then "tls-alpn"
        else "http";
      # the issuer has to reach the machine
      checksHere = challenge == "http" || challenge == "tls-alpn";

      # What this machine's instances behind this one serve: each is a
      # backend whose TLS is passed through (D215). One level only.
      onMachine = map (value: value.ingress) (builtins.filter (value: (value.ingress.instance or "") != "") (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "ingress" && scope.machineName == machine.name) exports)));
      handedOn = lib.optionals (!inner) (map (i: {
        inherit (i.behind) hostnames port;
        name = "instance-${i.instance}";
        machine = machine.name;
        instance = instanceName;
        address = "127.0.0.1";
        path = "/";
        protocol = "https";
        tls = "passthrough";
        proxyProtocol = 2;
        middlewares = [];
        healthPath = null;
        readTimeout = null;
        failedLogin = null;
        byTag = false;
        tag = null;
        entryPoint = null;
      }) (builtins.filter (i: i.behind.instance == instanceName) onMachine));
      mine = builtins.filter (e: e.instance == instanceName || (e.tag != null && lib.elem e.tag settings.tags)) (allEndpoints exports) ++ handedOn;
      where = e: "endpoint '${e.name}' of machine '${e.machine}'";
      inherit (settings) dashboard;
      dashboardNames = lib.optional (dashboard.enable && dashboard.hostname != null) dashboard.hostname;
      listeners = lib.optionalAttrs (settings.cluster != null && settings.gateway.enable) (lib.mapAttrs (name: l:
          l
          // lib.optionalAttrs (l.certificate == "var" && l.secret == null) {
            secret = "ingress-${instanceName}-${name}";
          })
        settings.gateway.listeners);
      hostnames = lib.unique (lib.concatMap (e: e.hostnames) mine ++ dashboardNames ++ map (l: l.hostname) (builtins.attrValues listeners));

      # --- the cluster (§6.2, §6.3)
      hasCluster = settings.cluster != null;
      known = clusterOf exports settings.cluster;
      clusterFacts = known.facts;
      inherit (known) apiServers;
      clusterCa = known.ca;
      onNode = clusterFacts != null && clusterFacts.members ? ${machine.name};
      poolBlocks = lib.concatMap (pool: pool.blocks) (builtins.attrValues (clusterFacts.pools or {}));
      hostPrefix = a:
        if isV6 a
        then "${a}/128"
        else "${a}/32";
      wholeCluster = settings.scope.kind == "cluster";
      gatewayNamespace =
        if settings.gateway.namespace != null
        then settings.gateway.namespace
        else lib.findFirst (_: true) "" settings.scope.namespaces;
      passthroughNames = map (l: l.hostname) (builtins.filter (l: l.tls == "passthrough") (builtins.attrValues listeners));
      # the entry machine's own names: no object of the cluster takes them
      hostSites = lib.unique (lib.concatMap (e: e.hostnames) mine ++ dashboardNames);
      hostPassthrough = lib.concatMap (e: lib.optionals (e.tls == "passthrough") e.hostnames) mine;
      hostEntryPoints = map (e: e.entryPoint) (builtins.filter isLayer4 mine);
      freeEntryPoints =
        lib.genAttrs ["tcp" "udp"] (protocol:
          builtins.attrNames (lib.filterAttrs (name: point: point.protocol == protocol && !lib.elem name hostEntryPoints) settings.entryPoints));
      terminatedListeners = map (l: l.hostname) (builtins.filter (l: l.tls == "terminate") (builtins.attrValues listeners));
      logins =
        lib.optionalAttrs (dashboard.enable && dashboard.login == "admin") {
          admin = {
            user = "admin";
            prompt = false;
          };
        }
        // settings.logins;
      loginGenerator = name: "ingress-${instanceName}-login-${name}";
      # The limit of the instance, ahead of everything. A route of the
      # cluster is not written here, so with one the entry point has it.
      rated = lib.optional (settings.limits.rate != null) "instance-rate";
      always = lib.optionals (!hasCluster) rated;
      # every middleware an endpoint may name
      middlewares =
        settings.middlewares
        // lib.mapAttrs (name: _: {
          basicAuth = {
            usersFile = "/run/credentials/ingress-${instanceName}.service/login-${name}";
            realm = name;
            # the backend never sees the password
            removeHeader = true;
          };
        })
        logins;

      parentOf = name: "*." + lib.concatStringsSep "." (builtins.tail (lib.splitString "." name));
      sourceOf = name: settings.certificates.names.${name} or settings.certificates.names.${parentOf name} or settings.certificates.default;
      terminated = lib.unique (lib.concatMap (e: lib.optionals (e.tls == "terminate" && !isLayer4 e) e.hostnames) mine ++ dashboardNames);
      # a name in `certificates.names` with the source ACME is ordered as
      # it is written: a wildcard there is a wildcard certificate
      ordered = lib.unique (builtins.filter (name: sourceOf name == "acme") terminated ++ builtins.attrNames (lib.filterAttrs (_: source: source == "acme") settings.certificates.names));
      wildcards = builtins.filter (lib.hasPrefix "*.") ordered;

      # what an entry point listens on: port, protocol and address, the
      # address in one spelling ("*" for a machine-wide instance)
      publicPorts =
        {
          web = {
            port = 80;
            protocol = "tcp";
            addresses = null;
          };
          websecure = {
            port = 443;
            protocol = "tcp";
            addresses = null;
          };
        }
        // settings.entryPoints;
      canonicalOf = entry: let
        found = map (r: r.address) (builtins.filter (r: r.entry == entry && r.address != null) (resolved.ipv4 ++ resolved.ipv6));
      in
        map (address: let
          c = canonical address;
        in
          if c == null
          then address
          else c)
        found;
      listens = point:
        map (address: "${point.protocol} ${toString point.port} on ${address}") (
          if wide
          then ["*"]
          else
            lib.unique (lib.concatMap canonicalOf (
              if point.addresses == null
              then written
              else point.addresses
            ))
        );

      # --- one backend per endpoint name, a server per machine
      grouped = lib.groupBy (e: e.name) mine;
      sameEverywhere = e: removeAttrs e ["machine" "address" "port" "network" "opensPorts" "byTag"];
      met = e:
        networks.between exports {
          from = machine.name;
          to = e.machine;
          inherit (e) network;
        };
      apart = e: e.machine != machine.name;
      byNetwork = e: apart e && (e.address == null || e.network != null);
      dial = e:
        if e.address != null
        then e.address
        else if e.machine == machine.name
        then "127.0.0.1"
        else (met e).address;
      # A private address whose link is down would follow the default
      # route: what goes to a backend leaves by its network only.
      kept = lib.unique (lib.concatMap (e: let
          found = met e;
          address = dial e;
        in
          lib.optional (byNetwork e && found.problem == null && found.own.interfaces != [] && ip.isLiteral address)
          "ip${lib.optionalString (isV6 address) "6"} daddr ${address} ${networks.protocolOf e} dport ${toString e.port} oifname != ${set (map (i: "\"${i}\"") found.own.interfaces)} counter drop")
        mine);
      kubernetesName = value: lib.hasInfix "@kubernetes" (builtins.toJSON value);

      problems =
        lib.optional (builtins.length entries > 1) "the instance has ${toString (builtins.length entries)} entry machines (${quoted entries}), and one machine serves an instance: give each its own instance; an address that moves between machines is `edge` with `floating-ip` (D256)"
        ++ map (_r: "`addresses`: \"node\", but netif gives machine '${machine.name}' no static address of that family on its link with the default route")
        (builtins.filter (r: r.address == null) (resolved.ipv4 ++ resolved.ipv6))
        ++ map (a: "`addresses.ipv4`: '${a}' is not \"node\" and no IPv4 address")
        (builtins.filter (a: a != "node" && !ip.isIpv4 a) settings.addresses.ipv4)
        ++ map (a: "`addresses.ipv6`: '${a}' is not \"node\" and no IPv6 address")
        (builtins.filter (a: a != "node" && (!isV6 a || canonical a == null)) settings.addresses.ipv6)
        ++ map (name: "entry point '${name}' has the name of a built-in one: web (80) and websecure (443) are always there")
        (builtins.filter (name: lib.elem name ["web" "websecure"]) (builtins.attrNames settings.entryPoints))
        ++ lib.concatLists (lib.mapAttrsToList (name: point:
            map (a: "entry point '${name}' names the address '${a}', which is not in the instance's `addresses`")
            (builtins.filter (a: !lib.elem a written) (
              if point.addresses == null
              then []
              else point.addresses
            )))
          settings.entryPoints)
        ++ map (l: "two entry points listen on ${l}") (duplicates (lib.concatMap listens (builtins.attrValues publicPorts)))
        ++ map (s: "`hostFirewall.sshSources`: '${s}' is no address and no network") (lib.optionals (settings.hostFirewall.sshSources != null) (builtins.filter (s: isSet s || !isSource s) settings.hostFirewall.sshSources))
        # --- who may come in
        ++ map (s:
          if isSet s
          then "`sources` names the range set '${setOf s}', which external-systems/pkgs does not pin: it has ${quoted (builtins.attrNames ipSets)}"
          else "`sources`: '${s}' is no address, no network and no `set:<name>`") (builtins.filter (s: !isSource s) settings.sources)
        ++ map (s: "`trustedProxies`: '${s}' is no address, no network and no pinned `set:<name>`") (builtins.filter (s: !isSource s) settings.trustedProxies)
        ++ lib.optional (lib.any (lib.hasSuffix "/0") settings.trustedProxies) "`trustedProxies` holds a network of everybody: any client could then name its own address"
        ++ lib.optional (restricted && lib.subtractLists (ranges settings.sources) proxies != []) "`trustedProxies` holds ${quoted (lib.take 3 (lib.subtractLists (ranges settings.sources) proxies))}, which `sources` does not: it could never connect"
        ++ lib.optional (settings.crowdsec.ssh.enable && !settings.crowdsec.enable) "`crowdsec.ssh.enable` has no effect without `crowdsec.enable`"
        ++ lib.optional (settings.crowdsec.community.share && !settings.crowdsec.community.enable) "`crowdsec.community.share` has no effect without `crowdsec.community.enable`"
        ++ lib.optional (proxies != [] && settings.crowdsec.enable && !plugin) "`trustedProxies` with `crowdsec.remediation = \"firewall\"`: the firewall sees the proxy only, and no ban would act: use \"plugin\""
        ++ lib.optional (plugin && lapiHost == null) "no address of '${lapi}', which runs CrowdSec's Local API, is known: put both machines in one tailnet"
        ++ lib.optional (mutual && !lib.hasInfix "-----BEGIN CERTIFICATE-----" clientCa) "`clientAuth.mode = \"require\"` needs `clientAuth.ca`, CA certificates as PEM text"
        ++ lib.optional (!mutual && settings.clientAuth.ca != null) "`clientAuth.ca` has no effect with `clientAuth.mode = \"off\"`"
        ++ lib.optionals mutual (
          map (h: "'${h}' is passed through, where Traefik cannot ask for a client certificate (`clientAuth`)") (hostPassthrough ++ passthroughNames)
        )
        # --- behind another instance
        ++ lib.optional (!inner && settings.behind.hostnames != []) "`behind.hostnames` is set without `behind.instance`"
        ++ lib.optionals inner (
          lib.optional (hostnames == [] && settings.behind.hostnames == []) "'${settings.behind.instance}' has no hostname to hand on: name them in `behind.hostnames`"
          ++ lib.optional settings.http3.enable "'${settings.behind.instance}' passes TCP on, and this instance would offer HTTP/3 at that one's address: set `http3.enable = false`"
          ++ lib.optional (checksHere && ordered != []) "the issuer's check may end at '${settings.behind.instance}': use `acme.challenge = \"dns\"`, or the source \"var\""
          ++ lib.optional (written == [] && settings.entryPoints != {}) "`entryPoints` need an address of the instance's own: '${settings.behind.instance}' hands on HTTPS only"
        )
        # --- the cluster
        # a hostname: labels with a letter in the last one, so no address
        ++ lib.optional (settings.gateway.statusAddress != null && builtins.match "([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z][a-z0-9-]*[a-z0-9]" settings.gateway.statusAddress == null) "`gateway.statusAddress` '${settings.gateway.statusAddress}' is no hostname in lower case (an address would name one family only)"
        ++ lib.optionals (!hasCluster) (
          lib.optional (settings.scope.namespaces != []) "`scope.namespaces` is set without a `cluster`"
          ++ lib.optional wholeCluster "`scope.kind` is set without a `cluster`"
          ++ lib.optional (settings.gateway.listeners != {}) "`gateway.listeners` is set without a `cluster`"
          ++ lib.optional (settings.gateway.annotations != {}) "`gateway.annotations` is set without a `cluster`"
          ++ lib.optional (settings.gateway.statusAddress != null) "`gateway.statusAddress` is set without a `cluster`"
          ++ lib.optional (settings.dnsTokenSecret != null) "`dnsTokenSecret` is set without a `cluster`"
        )
        ++ lib.optionals hasCluster (
          lib.optional (clusterFacts == null) "no kube service instance is named '${settings.cluster}' (`cluster`)"
          ++ lib.optional (clusterFacts != null && apiServers == []) "no server of the cluster '${settings.cluster}' has a known IPv4 address"
          # Cilium answers an address of a pool ahead of nftables
          ++ map (a: "the address '${a}' is in a load balancer pool of the cluster '${settings.cluster}', which this machine is a node of: Cilium would answer it, not Traefik") (lib.optionals onNode (builtins.filter (a: lib.any (block: cidr.overlap (hostPrefix a) block) poolBlocks) (lib.concatMap canonicalOf (lib.unique written))))
          ++ lib.optional (transportAddresses exports machine.name == []) "the cluster '${settings.cluster}' knows no address of this machine: a cluster on the tailnet has no Traefik in front of it from outside (`edge` is its entry)"
          ++ lib.optional (settings.scope.namespaces == []) "`scope.namespaces` is empty: the instance would read ${
            if wholeCluster
            then "no certificate"
            else "nothing"
          } of the cluster '${settings.cluster}'"
          ++ map (n: "`scope.namespaces` holds '${n}', which is the cluster's own: its Secrets are the cluster's keys") (builtins.filter (n: lib.hasPrefix "kube-" n) settings.scope.namespaces)
          ++ lib.optional (settings.scope.namespaces != [] && !lib.elem gatewayNamespace settings.scope.namespaces) "`gateway.namespace` '${gatewayNamespace}' is not in `scope.namespaces`"
          ++ lib.optional (!settings.gateway.enable && settings.gateway.listeners != {}) "`gateway.listeners` has no effect with `gateway.enable = false`"
          ++ lib.optional (!settings.gateway.enable && settings.gateway.annotations != {}) "`gateway.annotations` has no effect with `gateway.enable = false`"
          ++ lib.optionals (settings.gateway.annotations ? "cert-manager.io/issuer" || settings.gateway.annotations ? "cert-manager.io/cluster-issuer") (
            map (n: "listener '${n}' has its certificate from a clan var, and the annotation of `gateway.annotations` makes cert-manager write the same Secret: use one of them") (builtins.attrNames (lib.filterAttrs (_: l: l.tls == "terminate" && l.certificate == "var") listeners))
          )
          ++ lib.optional (listeners ? http) "a listener is named `http`, which is the plain one"
          ++ map (n: "listener '${n}' ends TLS and names no `secret`") (builtins.attrNames (lib.filterAttrs (_: l: l.tls == "terminate" && l.secret == null) listeners))
          ++ map (n: "listener '${n}' passes TLS through: its `secret` has no effect") (builtins.attrNames (lib.filterAttrs (_: l: l.tls == "passthrough" && l.secret != null) listeners))
          ++ map (n: "listener '${n}' passes TLS through: its `certificate` has no effect") (builtins.attrNames (lib.filterAttrs (_: l: l.tls == "passthrough" && l.certificate == "var") listeners))
          ++ lib.optional (settings.dnsTokenSecret != null && lib.elem settings.dnsTokenSecret.namespace settings.scope.namespaces) "`dnsTokenSecret.namespace` '${settings.dnsTokenSecret.namespace}' is in `scope.namespaces`, whose Secrets the entry machine reads: a DNS token stays in the cluster (D211)"
          ++ lib.optional (settings.dnsTokenSecret != null && lib.hasPrefix "kube-" settings.dnsTokenSecret.namespace) "`dnsTokenSecret.namespace` '${settings.dnsTokenSecret.namespace}' is the cluster's own"
          ++ map (h: "two listeners have the hostname '${h}'") (duplicates (map (l: l.hostname) (builtins.attrValues listeners)))
          ++ map (h: "'${h}' is a listener's and a host backend's: one of them would never be asked") (lib.intersectLists (map (l: l.hostname) (builtins.attrValues listeners)) (lib.concatMap (e: e.hostnames) mine ++ dashboardNames))
          # D206: Traefik gives everything under a terminated wildcard to
          # the wildcard
          ++ map (h: "'${h}' is passed through and lies under the listener '${parentOf h}', which would take it: name that listener's hostnames one by one (D206)") (builtins.filter (h: lib.elem (parentOf h) terminatedListeners) (passthroughNames ++ hostPassthrough))
          ++ map (h: "the site '${h}' of the entry machine lies under the listener '${parentOf h}', which passes TLS through: a TLSRoute could take it") (builtins.filter (h: lib.elem (parentOf h) passthroughNames) hostSites)
        )
        # --- certificates
        ++ lib.optional (ordered != [] && settings.acme == null) "no certificate for ${quoted ordered}: set `acme`, or give the name the source \"var\" in `certificates`"
        ++ lib.optionals (settings.acme != null) (
          lib.optional (challenge == "http" && hasCluster) "`acme.challenge = \"http\"` would take cert-manager's path on port 80 from the cluster '${toString settings.cluster}': leave it unset, or use \"dns\""
          ++ lib.optional (challenge == "dns" && settings.acme.dnsProvider == null) "`acme.challenge = \"dns\"` needs `acme.dnsProvider`"
          ++ lib.optionals (checksHere && ordered != []) (
            lib.optional restricted "the issuer checks from addresses it does not publish, and `sources` keeps them out: use `acme.challenge = \"dns\"`, or the source \"var\""
            ++ lib.optional (wildcards != []) "an issuer gives no wildcard certificate (${quoted wildcards}) over port 80 or 443: use `acme.challenge = \"dns\"`, or the source \"var\""
          )
        )
        # --- backends
        ++ lib.concatMap (e:
          lib.optional (e.port == 0) "${where e} has no port"
          ++ lib.optional (e.instance != null && e.tag != null) "${where e} names an instance and a tag: give one"
          ++ lib.optional (!isLayer4 e && e.hostnames == []) "${where e} speaks ${e.protocol} and has no hostname"
          ++ lib.optional (isLayer4 e && e.entryPoint == null) "${where e} speaks ${e.protocol} and names no `entryPoint`"
          ++ lib.optional (!isLayer4 e && e.entryPoint != null) "${where e} speaks ${e.protocol}: `entryPoint` is for tcp and udp"
          ++ lib.optional (isLayer4 e && e.entryPoint != null && !(settings.entryPoints ? ${e.entryPoint})) "${where e} wants the entry point '${e.entryPoint}', which the instance does not declare"
          ++ lib.optional (isLayer4 e && settings.entryPoints ? ${toString e.entryPoint} && settings.entryPoints.${e.entryPoint}.protocol != e.protocol) "${where e} speaks ${e.protocol}, and the entry point '${e.entryPoint}' is ${settings.entryPoints.${e.entryPoint}.protocol}"
          ++ lib.optional (e.proxyProtocol != null && e.protocol != "tcp" && e.tls != "passthrough") "${where e} sets `proxyProtocol`, which is for `tcp` and TLS passthrough: an HTTP service gets the client's address in a header, and Traefik has no such thing for udp"
          ++ lib.optional (e.tls == "passthrough" && (e.path != "/" || isLayer4 e)) "${where e}: with TLS passthrough Traefik sees the hostname only, so it takes no path and needs an HTTP protocol"
          ++ lib.optional (e.readTimeout != null && settings.limits.timeouts.read != 0 && e.readTimeout > settings.limits.timeouts.read) "${where e} needs ${toString e.readTimeout} s for a request, the instance allows ${toString settings.limits.timeouts.read}: raise `limits.timeouts.read` (for every site of the instance), or give it an instance of its own"
          ++ lib.optional (builtins.match "[A-Za-z0-9_-]+" e.name == null) "${where e}: a name has letters, digits, '-' and '_' only"
          ++ lib.optional (isLayer4 e && e.hostnames != []) "${where e} speaks ${e.protocol}: it takes the whole entry point, and hostnames have no effect"
          ++ lib.optional (e.middlewares != [] && (isLayer4 e || e.tls == "passthrough")) "${where e} names middlewares, which work on HTTP that Traefik terminates only"
          ++ map (m:
            if lib.hasInfix "@" m
            then "${where e} names the middleware '${m}' of another provider: a host site uses the instance's own `middlewares` only (D213)"
            else "${where e} names the middleware '${m}', which the instance does not define")
          (builtins.filter (m: !(middlewares ? ${m})) e.middlewares)
          ++ lib.optional (apart e && !e.opensPorts && !(roles.backend.machines or {} ? ${e.machine})) "${where e} is on another machine, whose port only the role `backend` opens: give '${e.machine}' that role"
          ++ lib.optional (e.failedLogin != null && (isLayer4 e || e.tls == "passthrough")) "${where e} has a `failedLogin`, which is read in HTTP that Traefik terminates only"
          ++ lib.optional (byNetwork e && (met e).problem != null) "${where e} ${toString (met e).problem}")
        mine
        ++ map (name: "`${name}` is a middleware of the service itself: take another name")
        (builtins.filter (name: middlewares ? ${name}) ["instance-rate" "instance-bans" "instance-headers" "instance-https" "dashboard-limit" "dashboard-sources" "acme-retry"])
        ++ map (name: "`${name}` is a middleware and a login: one name is one middleware")
        (lib.intersectLists (builtins.attrNames settings.middlewares) (builtins.attrNames logins))
        ++ lib.optionals dashboard.enable (
          lib.optional (dashboard.hostname == null) "`dashboard.enable` needs `dashboard.hostname`"
          ++ lib.optional (!(logins ? ${dashboard.login})) "the dashboard is behind the login '${dashboard.login}', which `logins` does not have"
          ++ lib.optional (lib.any (e: lib.elem dashboard.hostname e.hostnames) mine) "'${toString dashboard.hostname}' is the dashboard's and a backend's: give the dashboard a hostname of its own"
        )
        ++ map (name: "middleware '${name}' names a Kubernetes object: a host site would stop with the cluster (D213)")
        (builtins.filter (name: kubernetesName settings.middlewares.${name}) (builtins.attrNames settings.middlewares))
        ++ map (name: "endpoint '${name}' is declared with different settings on ${quoted (map (e: e.machine) grouped.${name})}: one name is one backend")
        (builtins.filter (name: builtins.length (lib.unique (map sameEverywhere grouped.${name})) > 1) (builtins.attrNames grouped))
        # The same endpoint name on several machines is one backend with
        # several servers; two names on one place are a conflict.
        ++ map (place: "two backends want ${place}") (duplicates (map (claim: claim.place) (lib.unique (lib.concatMap (e:
            map (place: {
              inherit place;
              inherit (e) name;
            }) (
              if isLayer4 e
              then lib.optional (e.entryPoint != null) "the entry point '${e.entryPoint}'"
              else map (h: "${h}${e.path}") e.hostnames
            ))
          mine))))
        ++ map (h: "'${h}' is passed through by one backend and terminated for another") (lib.intersectLists terminated (lib.concatMap (e: lib.optionals (e.tls == "passthrough") e.hostnames) mine));

      # --- what runs
      unit = "ingress-${instanceName}";
      stateDir = "/var/lib/${unit}";
      logDir = "/var/log/ingress/${instanceName}";
      credentialsDir = "/run/credentials/${unit}.service";
      ownPorts = traefik.ports {
        base = settings.portBase;
        extra = builtins.attrNames settings.entryPoints;
      };

      # The name a certificate is held under: a wildcard of
      # `certificates.names` covers its hostnames with one.
      certificateOf = name:
        if settings.certificates.names ? ${name}
        then name
        else if settings.certificates.names ? ${parentOf name}
        then parentOf name
        else name;
      tlsOf = name:
        if sourceOf name == "acme"
        then {
          certResolver = "acme";
          domains = [{main = certificateOf name;}];
        }
        else {};
      varCertificates = lib.unique (map certificateOf (builtins.filter (name: sourceOf name == "var") terminated));
      inherit (identity) fileName;
      certificateGenerator = identity.certificateGeneratorName instanceName;

      dynamicFiles =
        lib.mapAttrs' (name: group:
          lib.nameValuePair "backend-${name}.yaml" (traefik.backend {
            inherit name tlsOf always;
            endpoint = builtins.head group;
            servers =
              map (e: {
                address = dial e;
                inherit (e) port;
              })
              group;
          }))
        grouped
        // lib.optionalAttrs (middlewares != {}) {
          "middlewares.yaml" = {http = {inherit middlewares;};};
        }
        // lib.optionalAttrs (rated != [] || atEntryPoint != []) {
          "instance.yaml".http.middlewares =
            lib.optionalAttrs (rated != []) {instance-rate.rateLimit = traefik.rateLimit proxied settings.limits.rate;}
            // lib.optionalAttrs proxied {instance-headers = traefik.forwardedOnly;}
            // lib.optionalAttrs plugin {
              instance-bans = traefik.bans {
                inherit proxies;
                host = lapiHost;
                keyFile = "${credentialsDir}/crowdsec-key";
              };
            };
        }
        // lib.optionalAttrs httpChallenge {"redirect.yaml" = traefik.challengeOpen;}
        // lib.optionalAttrs (dashboardNames != []) {
          "dashboard.yaml" = traefik.dashboard {
            inherit (dashboard) hostname login sources;
            inherit always proxied;
            tls = tlsOf dashboard.hostname;
          };
        }
        // {
          "tls.yaml" =
            traefik.tls (
              if mutual
              then clientCa
              else null
            ) (map (name: {
                certFile = "${credentialsDir}/${fileName name}.crt";
                keyFile = "${credentialsDir}/${fileName name}.key";
              })
              varCertificates);
        };

      # The public address and port of every entry point, to Traefik's own
      # port. Never loopback: a service there keeps its ports.
      publicWithQuic =
        publicPorts
        // lib.optionalAttrs settings.http3.enable {
          http3 =
            publicPorts.websecure
            // {
              protocol = "udp";
              own = "websecure";
            };
        };
      redirectsFrom = who:
        lib.concatLists (lib.mapAttrsToList (name: point: let
            to = "${point.protocol} dport ${toString point.port} counter redirect to :${toString ownPorts.${point.own or name}}";
            found =
              if wide
              then []
              else
                lib.concatMap canonicalOf (
                  if point.addresses == null
                  then written
                  else point.addresses
                );
            of = family: v6: let
              list = lib.unique (builtins.filter (a: isV6 a == v6) found);
            in
              lib.optional (list != []) "${who family}${family} daddr ${set list} ${to}";
          in
            if wide
            then ["${who "ip"}fib daddr type local ip daddr != 127.0.0.0/8 ${to}" "${who "ip6"}fib daddr type local ip6 daddr != ::1 ${to}"]
            else of "ip" false ++ of "ip6" true)
          publicWithQuic);
      redirects = redirectsFrom (family:
        lib.optionalString restricted "${family} saddr @sources${
          if family == "ip"
          then "4"
          else "6"
        } ");
      # Everybody else gets no redirect, and the firewall drops them at
      # the public port. A named set may hold ranges that overlap.
      sourceSets = lib.optionals restricted (map ({
        family,
        v6,
      }: let
        list = builtins.filter (a: isV6 a == v6) (ranges settings.sources);
      in "set sources${family} { type ipv${family}_addr; flags interval; auto-merge; ${lib.optionalString (list != []) "elements = ${set list}; "}}") [
        {
          family = "4";
          v6 = false;
        }
        {
          family = "6";
          v6 = true;
        }
      ]);
      # New connections of one client (an IPv6 client is its /64), ahead
      # of the redirects. A set that is full limits nobody.
      connections = settings.limits.connections;
      limited = connections != null;
      limitSets = lib.optionals limited (map (family: "set clients${family} { type ipv${family}_addr; size 65536; flags dynamic,timeout; timeout 1m; }") ["4" "6"]);
      limitChain = lib.optionalString limited ''
        chain connections {
          type filter hook prerouting priority mangle; policy accept;
          ct state != new accept
          ${lib.concatMapStringsSep "\n  " (range: "ip${lib.optionalString (isV6 range) "6"} saddr ${range} accept") proxies}
          ${lib.concatStringsSep "\n  " (lib.concatLists (lib.mapAttrsToList (_: point: let
            ports = "${point.protocol} dport ${toString point.port}";
            found = lib.unique (lib.concatMap canonicalOf (
              if point.addresses == null
              then written
              else point.addresses
            ));
            to = v6: let
              list = builtins.filter (a: isV6 a == v6) found;
              family = "ip${lib.optionalString v6 "6"}";
            in
              if wide
              then "fib daddr type local "
              else if list == []
              then null
              else "${family} daddr ${set list} ";
            over = "limit rate over ${toString connections.perSecond}/second burst ${toString connections.burst} packets } counter drop";
          in
            lib.optional (to false != null) "${to false}${ports} update @clients4 { ip saddr ${over}"
            ++ lib.optional (to true != null) "${to true}${ports} update @clients6 { ip6 saddr & ffff:ffff:ffff:ffff:: ${over}")
          publicWithQuic))}
        }
      '';
    in {
      exports = mkExports {
        tailnet = let
          # a machine that may serve or use the bans of another
          crowdsec = crowdsecTailnet {
            inherit exports roles;
            machineName = machine.name;
            localApi =
              if settings.crowdsec.enable
              then settings.crowdsec.localApi
              else null;
          };
          # a backend that opens its port by this machine's tag (D315)
          dials =
            lib.any (e:
              # the role `backend` opens every port by it
              (e.byTag || !e.opensPorts)
              && networks.overTailnet exports {
                from = machine.name;
                to = e.machine;
                endpoint = e;
              })
            (builtins.filter (e: e.instance == instanceName || (e.tag != null && lib.elem e.tag settings.tags)) (allEndpoints exports));
        in {
          tags = crowdsec.tags ++ lib.optional dials (networks.entryTagOf instanceName);
          inherit (crowdsec) grants;
        };
        ingress = {
          instance = instanceName;
          inherit (settings) cluster tags;
          healthPort = ownPorts.ping;
          scope = settings.scope.kind;
          inherit (settings.scope) namespaces;
          gateway = {
            enable = hasCluster && settings.gateway.enable;
            namespace = gatewayNamespace;
            httpPort = ownPorts.web;
            httpsPort = ownPorts.websecure;
            inherit (settings.gateway) annotations;
            listeners = lib.mapAttrs (_: l: l // {ownPort = ownPorts.websecure;}) listeners;
            reservedPorts = map (name: ownPorts.${name}) (["web" "websecure"] ++ lib.unique (builtins.filter (name: settings.entryPoints ? ${name}) hostEntryPoints));
          };
          clientCa =
            if hasCluster && mutual
            then clientCa
            else "";
          dnsTokenSecret =
            if hasCluster
            then settings.dnsTokenSecret
            else null;
          providers.crd = hasCluster && settings.providers.crd.enable;
          sites = {
            hostnames = lib.sort builtins.lessThan hostSites;
            inherit freeEntryPoints;
          };
          hostnames = lib.sort builtins.lessThan hostnames;
          behind = {
            inherit (settings.behind) instance;
            hostnames = lib.optionals inner (lib.unique (hostnames ++ settings.behind.hostnames));
            port = ownPorts.websecure;
          };
          dns = {
            inherit (settings.dns) zones;
            targets =
              lib.mapAttrs (family: list:
                # a family it has no address in arrives at the front's
                if inner && list == []
                then lib.concatMap (i: i.dns.targets.${family}) (builtins.filter (i: i.instance == settings.behind.instance && i.behind.instance == null) onMachine)
                else
                  map (r: {
                    inherit (r) kind;
                    address = plain r.address;
                  }) (builtins.filter (r: r.address != null) list))
              resolved;
          };
        };
      };

      nixosModule = {
        config,
        lib,
        pkgs,
        ...
      }: let
        # JSON is YAML. Traefik picks the parser by the file's name.
        yaml = name: value: pkgs.writeText name (builtins.toJSON value);
        files = lib.mapAttrs yaml dynamicFiles;
        inherit (config.clan.core.vars) generators;
        # A middleware nobody uses, different every time.
        writeRetry = ''printf '{"http":{"middlewares":{"acme-retry":{"headers":{"customRequestHeaders":{"X-Unused":"%s"}}}}}}' "$(date +%s%N)" > /run/${unit}/retry.yaml'';
        dnsToken = challenge == "dns";
        pluginPackage = pluginFor pkgs.stdenv.hostPlatform.system;
        # A var that changes is read at the next start only.
        restarted.restartUnits = ["${unit}.service"];
        table = ''
          ${lib.concatStringsSep "\n" (sourceSets ++ limitSets)}
          ${limitChain}
          chain from-outside {
            type nat hook prerouting priority dstnat - 10; policy accept;
            ${lib.concatStringsSep "\n  " redirects}
          }
          # the machine's own requests to its public addresses
          chain from-here {
            type nat hook output priority -110; policy accept;
            ${lib.concatStringsSep "\n  " (redirectsFrom (_: ""))}
          }
          chain to-backends {
            type filter hook output priority filter; policy accept;
            ${lib.concatStringsSep "\n  " kept}
          }
        '';
      in {
        assertions =
          map (problem: {
            assertion = false;
            message = "ingress/${instanceName}: machine '${machine.name}': ${problem}";
          })
          (problems
            ++ lib.optional (!config.networking.nftables.enable) "needs `networking.nftables.enable`: its public ports are redirects in nftables"
            ++ lib.optional (hasCluster && clusterFacts != null && clusterCa == "") "the CA of the cluster '${settings.cluster}' is not generated yet: run `clan vars generate` for its servers first"
            ++ lib.optional (builtins.stringLength unit > 31) "the instance's name is longer than 23 characters, and it is part of a user's name");
        warnings = ["ingress/${instanceName}: in development (specs/ingress.md §15): host services, and Gateway API objects of one cluster per instance"];

        clan.core.vars.generators =
          lib.optionalAttrs hasCluster (identity.generator {
            inherit pkgs;
            instance = instanceName;
          })
          // lib.foldl' (all: name:
            all
            // lib.mapAttrs (_: generator:
              generator
              // {
                files = {
                  certificate = restarted;
                  key = restarted;
                };
              }) (identity.certificateGenerator {
              instance = instanceName;
              hostname = name;
            })) {}
          varCertificates
          // lib.listToAttrs (map (name:
              lib.nameValuePair "${unit}-middleware-${name}" {
                share = true;
                prompts.value = {
                  description = "ingress ${instanceName}: the file '${name}' of a middleware";
                  type = "multiline-hidden";
                };
                files.value = restarted;
                script = ''cp "$prompts/value" "$out/value"'';
              })
            settings.middlewareSecrets)
          // lib.mapAttrs' (name: login:
            lib.nameValuePair (loginGenerator name) {
              share = true;
              prompts = lib.optionalAttrs login.prompt {
                password = {
                  description = "ingress ${instanceName}: the password of the login '${name}' (empty: generate one)";
                  type = "hidden";
                };
              };
              files = {
                # for people: read it with `clan vars get`
                password.deploy = false;
                users = restarted;
              };
              runtimeInputs = [pkgs.coreutils pkgs.mkpasswd pkgs.xkcdpass];
              script = ''
                password=""
                ${lib.optionalString login.prompt ''password="$(tr -d '\n' < "$prompts/password")"''}
                if [ -z "$password" ]; then
                  password="$(xkcdpass --numwords 6 --delimiter - --count 1 | tr -d '\n')"
                fi
                printf %s "$password" > "$out/password"
                # Traefik takes MD5, SHA1 or bcrypt
                hash="$(mkpasswd --method=bcrypt --rounds=10 --stdin < "$out/password")"
                printf '%s:%s\n' ${lib.escapeShellArg login.user} "$hash" > "$out/users"
              '';
            })
          logins
          // lib.optionalAttrs dnsToken {
            "${unit}-dns" = {
              share = true;
              prompts.environment = {
                description = "ingress ${instanceName}: the variables Traefik's DNS provider '${toString settings.acme.dnsProvider}' reads, one NAME=value per line. A token for the one zone only";
                type = "multiline-hidden";
              };
              files.environment = restarted;
              script = ''cp "$prompts/environment" "$out/environment"'';
            };
          };

        environment.etc =
          lib.mapAttrs' (name: source: lib.nameValuePair "ingress/${instanceName}/${name}" {inherit source;}) files
          // lib.optionalAttrs (ordered != []) {
            # written at run time, by the retry below
            "ingress/${instanceName}/retry.yaml".source = "/run/${unit}/retry.yaml";
          };

        users = {
          groups.ingress = {};
          users.${unit} = {
            isSystemUser = true;
            group = "ingress";
          };
        };

        networking = {
          nftables = {
            enable = lib.mkDefault true;
            tables.${unit} = {
              family = "inet";
              content = table;
            };
          };
          # Traefik's own ports take redirected packets only.
          firewall.extraInputRules = lib.concatStringsSep "\n" (lib.mapAttrsToList (protocol: list: "ct status dnat ${protocol} dport ${set list} accept") (
              lib.filterAttrs (_: list: list != []) (lib.genAttrs ["tcp" "udp"] (protocol:
                lib.mapAttrsToList (name: _: ownPorts.${name}) (lib.filterAttrs (_: point: point.protocol == protocol) publicPorts)
                ++ lib.optional (protocol == "udp" && settings.http3.enable) ownPorts.websecure))
            )
            ++ lib.optionals settings.metrics.enable (lib.concatMap (family: let
              list = builtins.filter (a: isV6 a == (family == "ip6")) settings.metrics.sources;
            in
              lib.optional (list != []) "${family} saddr ${set list} tcp dport ${toString ownPorts.metrics} accept") ["ip" "ip6"]));
        };

        services.logrotate.settings.${unit} = {
          files = "${logDir}/*.log";
          su = "${unit} ingress";
          frequency = "daily";
          maxsize = "500M";
          rotate = 14;
          compress = true;
          delaycompress = true;
          missingok = true;
          notifempty = true;
          # Traefik opens its log again
          postrotate = "${config.systemd.package}/bin/systemctl kill --signal=USR1 --kill-whom=main ${unit}.service || true";
        };

        # Traefik orders a certificate when its configuration changes, and
        # never again when that order fails: a site deployed before its
        # DNS points here would stay without one. This changes a file
        # that means nothing and reloads, while a name is missing. Let's
        # Encrypt allows 5 failures per name an hour, and 1152 in a row:
        # four an hour at first, one in two hours after two hours, one a
        # day after a day.
        systemd = {
          timers."${unit}-acme-retry" = lib.mkIf (ordered != []) {
            wantedBy = ["timers.target"];
            timerConfig = {
              OnBootSec = "15min";
              OnUnitActiveSec = "15min";
              RandomizedDelaySec = "1min";
            };
          };
          services = lib.mkMerge [
            {
              "${unit}-api" = lib.mkIf hasCluster (apiFront {
                inherit pkgs unit;
                servers = apiServers;
                port = ownPorts.api;
                ca = pkgs.writeText "${unit}-cluster-ca.crt" clusterCa;
                tokenPath = generators.${identity.generatorName instanceName}.files.token.path;
              });

              "${unit}-acme-retry" = lib.mkIf (ordered != []) {
                description = "Order the missing certificates of ingress instance ${instanceName} again";
                path = [pkgs.jq];
                serviceConfig = {
                  Type = "oneshot";
                  User = unit;
                  Group = "ingress";
                  ReadWritePaths = [stateDir "-/run/${unit}"];
                  CapabilityBoundingSet = "";
                  NoNewPrivileges = true;
                  PrivateDevices = true;
                  PrivateNetwork = true;
                  PrivateTmp = true;
                  ProtectHome = true;
                  ProtectSystem = "strict";
                };
                script = ''
                      pid="$(systemctl show --property MainPID --value ${unit}.service)"
                      [ "$pid" != 0 ] || exit 0
                      have="$(jq -r '.acme.Certificates[]?.domain.main' ${stateDir}/acme.json 2>/dev/null || true)"
                      missing=()
                      for name in ${lib.escapeShellArgs (lib.unique (map certificateOf ordered))}; do
                        grep -Fx -- "$name" <<< "$have" >/dev/null || missing+=("$name")
                      done
                      count=${stateDir}/retries
                      if [ "''${#missing[@]}" = 0 ]; then
                        rm -f "$count"
                        exit 0
                      fi
                      tries="$(cat "$count" 2>/dev/null || echo 0)"
                      echo $((tries + 1)) > "$count"
                      every=1
                  [ "$tries" -lt 8 ] || every=8
                  [ "$tries" -lt 96 ] || every=96
                  if [ $((tries % every)) != 0 ]; then
                        echo "no certificate yet for: ''${missing[*]} (try $tries, waiting)"
                        exit 0
                      fi
                      echo "no certificate yet for: ''${missing[*]}: ordering again"
                      ${writeRetry}
                      kill -HUP "$pid"
                '';
              };

              ${unit} = {
                description = "Traefik, ingress instance ${instanceName}";
                wantedBy = ["multi-user.target"];
                wants = ["network-online.target"];
                after = ["network-online.target" "nftables.service"];
                # A site, a middleware: Traefik reads its files again, and no
                # connection drops. Anything else restarts it in place
                # (NixOS' default stops it for the whole activation).
                reloadTriggers = builtins.attrValues files;
                stopIfChanged = false;
                preStart = lib.mkIf (ordered != []) writeRetry;
                serviceConfig =
                  {
                    Type = "notify";
                    User = unit;
                    Group = "ingress";
                    UMask = "0027";
                    ExecStart = "${lib.getExe (traefikFor pkgs.stdenv.hostPlatform.system)} --configFile=${yaml "${unit}.yaml" (traefik.static {
                      inherit ownPorts stateDir logDir httpChallenge;
                      inherit (settings) entryPoints;
                      acme =
                        if settings.acme == null
                        then null
                        else settings.acme // {inherit challenge;};
                      inherit (settings.limits) timeouts;
                      metrics =
                        if settings.metrics.enable
                        then {elsewhere = settings.metrics.sources != [];}
                        else null;
                      dashboard = dashboard.enable;
                      http3 = settings.http3.enable;
                      configDir = "/etc/ingress/${instanceName}";
                      first = atEntryPoint;
                      handedOver = inner;
                      inherit proxies;
                      plugin =
                        if plugin
                        then pluginPackage.moduleName
                        else null;
                      kubernetes = let
                        access = {
                          endpoint = "https://127.0.0.1:${toString ownPorts.api}";
                          token = "/run/credentials/${unit}.service/cluster-token";
                          certAuthFilePath = pkgs.writeText "${unit}-cluster-ca.crt" clusterCa;
                        };
                        # what it watches, and where it reads Secrets
                        scope =
                          if wholeCluster
                          then {secretNamespaces = settings.scope.namespaces;}
                          else {inherit (settings.scope) namespaces;};
                        class = identity.class instanceName;
                      in
                        lib.optionalAttrs hasCluster {
                          kubernetesGateway =
                            access
                            // scope
                            // {
                              gatewayClass = class;
                              # Traefik's default lets a route of any namespace
                              # name `api@internal`, past the dashboard's login,
                              # and the entry machine's own services.
                              crossProviderNamespaces = [];
                            }
                            // lib.optionalAttrs (settings.gateway.statusAddress != null) {
                              statusAddress.hostname = settings.gateway.statusAddress;
                            };
                        }
                        // lib.optionalAttrs (hasCluster && settings.providers.crd.enable) {
                          kubernetesCRD =
                            access
                            // scope
                            // {
                              ingressClass = class;
                              # no namespace: that name cannot exist
                              defaultTLSResourcesNamespace = "none.invalid";
                              disableClusterScopeResources = true;
                              safeNaming = true;
                            }
                            # The instance's middlewares, `<name>@file`
                            # (D213). It opens its services too: those the
                            # admission rules refuse (§6.6). Unset is every
                            # namespace: which ones join is known at run time.
                            // lib.optionalAttrs (!wholeCluster) {crossProviderNamespaces = settings.scope.namespaces;};
                        };
                    })}";
                    ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
                    Restart = "always";
                    RestartSec = 2;
                    LimitNOFILE = 1048576;
                    StateDirectory = unit;
                    StateDirectoryMode = "0700";
                    RuntimeDirectory = unit;
                    LogsDirectory = "ingress/${instanceName}";
                    LogsDirectoryMode = "0750";
                    LoadCredential =
                      lib.concatMap (name: let
                        inherit (generators.${certificateGenerator name}) files;
                      in [
                        "${fileName name}.crt:${files.certificate.path}"
                        "${fileName name}.key:${files.key.path}"
                      ])
                      varCertificates
                      ++ lib.optional hasCluster "cluster-token:${generators.${identity.generatorName instanceName}.files.token.path}"
                      ++ lib.optional plugin "crowdsec-key:${generators.${pluginKey}.files.key.path}"
                      ++ map (name: "${name}:${generators."${unit}-middleware-${name}".files.value.path}") settings.middlewareSecrets
                      ++ map (name: "login-${name}:${generators.${loginGenerator name}.files.users.path}") (builtins.attrNames logins);
                    # No capability: every port is above 1024.
                    CapabilityBoundingSet = "";
                    LockPersonality = true;
                    NoNewPrivileges = true;
                    PrivateDevices = true;
                    PrivateTmp = true;
                    ProtectClock = true;
                    ProtectControlGroups = true;
                    ProtectHome = true;
                    ProtectHostname = true;
                    ProtectKernelLogs = true;
                    ProtectKernelModules = true;
                    ProtectKernelTunables = true;
                    # the arguments of other processes are not its business
                    ProtectProc = "invisible";
                    ProtectSystem = "strict";
                    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK"];
                    RestrictNamespaces = true;
                    RestrictRealtime = true;
                    RestrictSUIDSGID = true;
                    SystemCallArchitectures = "native";
                  }
                  # Traefik reads a local plugin from its working directory.
                  // lib.optionalAttrs plugin {WorkingDirectory = pluginPackage;}
                  // lib.optionalAttrs dnsToken {EnvironmentFile = generators."${unit}-dns".files.environment.path;};
              };
            }
          ];
        };
      };
    };
  };

  roles.backend = {
    description = "A machine whose endpoints entry machines elsewhere dial: it opens their ports for those machines only, and may name endpoints no clan service exports";
    interface.options = {
      endpoints = mkOption {
        type = types.attrsOf (types.submodule (import ./endpoint-options.nix {inherit lib;}));
        default = {};
        description = "What this machine asks to have fronted, by name: a systemd service, a container's published port. An endpoint without `instance` and `tag` goes to the instance of this role.";
      };
      sources = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["100.64.0.3"];
        description = "Addresses the entry machines come from beside those of a LAN they share, as on a tailnet.";
      };
    };
    perInstance = {
      instanceName,
      settings,
      machine,
      roles,
      exports,
      mkExports,
      ...
    }: let
      entries = roles.entry.machines or {};
      tags = lib.unique (lib.concatMap (m: m.settings.tags) (builtins.attrValues entries));
      others = builtins.filter (name: name != machine.name) (builtins.attrNames entries);
      # a service that opens its own ports needs nothing here
      mine = builtins.filter (e: e.machine == machine.name && !e.opensPorts && e.port != 0 && (e.instance == instanceName || (e.tag != null && lib.elem e.tag tags))) (allEndpoints exports);
      firewall = networks.opening {
        inherit exports others;
        inherit (settings) sources;
        machine = machine.name;
        endpoints = mine;
        name = instanceName;
      };
      tagged = networks.tagged {
        inherit exports;
        machine = machine.name;
        entries =
          map (name: {
            instance = instanceName;
            machine = name;
          })
          others;
        endpoints = mine;
        name = instanceName;
      };
    in {
      exports = mkExports {
        ingress_backend = {
          endpoints =
            lib.mapAttrs (_: endpoint:
              endpoint
              // lib.optionalAttrs (endpoint.instance == null && endpoint.tag == null) {instance = instanceName;})
            settings.endpoints;
        };
        tailnet = tagged.exported;
      };
      nixosModule = {config, ...}: {
        assertions = [
          {
            assertion = firewall.closed == [];
            message = "ingress/${instanceName}: machine '${machine.name}': no address of the entry machines ${quoted others} is known for ${quoted (map (e: e.name) firewall.closed)}: put them in one tailnet with this machine, or set the role's `sources`";
          }
          {
            assertion = others == [] || mine == [] || config.networking.nftables.enable;
            message = "ingress/${instanceName}: machine '${machine.name}': needs `networking.nftables.enable`";
          }
        ];
        imports = [tagged.module];
        inherit (firewall) networking;
      };
    };
  };

  roles.reader = {
    description = "A machine outside a cluster whose CrowdSec engine reads the access logs of proxies in it, through the Kubernetes API (D253)";
    interface.options = {
      cluster = mkOption {
        type = types.str;
        example = "prod";
        description = "The kube instance the proxies run in. Its servers give this machine an identity that reads pods and their logs in the namespaces of `proxies`, and nothing else.";
      };
      proxies = mkOption {
        type = types.attrsOf (types.submodule {
          options = {
            namespace = mkOption {
              type = types.str;
              example = "envoy-gateway-system";
              description = "The namespace of the proxy's pods. Whoever may run a pod with the labels there can have anybody banned: keep it the proxy's own.";
            };
            selector = mkOption {
              type = types.strMatching ".+";
              example = "app.kubernetes.io/component=proxy";
              description = "The label selector of the pods. A new gateway with these labels is read without a deploy.";
            };
            format = mkOption {
              type = types.enum ["envoy" "traefik"];
              default = "envoy";
              description = "The access log: `envoy` is Envoy Gateway's own JSON, `traefik` Traefik's JSON or common format.";
            };
          };
        });
        default = {};
        description = "The proxies to read, by name.";
      };
      apiPort = mkOption {
        type = types.port;
        default = 17992;
        description = "The port on loopback of the way to the cluster's API servers. Two instances with this role on one machine need two.";
      };
      localApi = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "entry-0";
        description = "As `crowdsec.localApi` of an entry machine. Null: this machine's own, which others may name.";
      };
      never = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["198.51.100.0/24"];
        description = "Addresses and networks that are never banned. The addresses of every machine with a role that bans or is banned from are always in it.";
      };
    };
    perInstance = {
      instanceName,
      settings,
      machine,
      exports,
      mkExports,
      roles,
      ...
    }: let
      cluster = clusterOf exports settings.cluster;
      unit = "ingress-logs-${instanceName}";
      generator = identity.logsGeneratorName instanceName;
      # the cluster gives its servers no address before they run
      byTag = cluster.facts != null && cluster.apiServers == [] && onTailnet exports machine.name;
      serversFile = "/run/${unit}-servers/servers.cfg";
      crowdsec = crowdsecTailnet {
        inherit exports roles;
        machineName = machine.name;
        inherit (settings) localApi;
      };
    in {
      exports = mkExports {
        tailnet = {
          tags = crowdsec.tags ++ lib.optional byTag (logsTagOf instanceName);
          grants =
            crowdsec.grants
            ++ lib.optional byTag {
              src = [(logsTagOf instanceName)];
              dst = ["tag:${settings.cluster}-server"];
              ip = ["tcp:${toString cluster.facts.apiPort}"];
            };
        };
        ingress_logs = {
          instance = instanceName;
          inherit (settings) cluster;
          tag =
            if byTag
            then logsTagOf instanceName
            else null;
          namespaces = lib.unique (lib.mapAttrsToList (_: p: p.namespace) settings.proxies);
        };
      };
      nixosModule = {
        config,
        pkgs,
        ...
      }: {
        imports = [../../lib/tailnet-peers];
        clanServices.tailnetPeers.queries = lib.mkIf byTag {
          ${unit} = {
            tags = ["tag:${settings.cluster}-server"];
            required = false;
            run = pkgs.writeShellScript "${unit}-servers" ''
              set -eu
              new=$(${lib.getExe pkgs.jq} -r '[.peers[].ipv4 | select(. != null)] | unique | .[] | "    server s\(gsub("[.]"; "-")) \(.):${toString cluster.facts.apiPort}"' "$1")
              if [ -z "$new" ] || [ "$(cat ${serversFile} 2>/dev/null || true)" = "$new" ]; then exit 0; fi
              ${pkgs.coreutils}/bin/mkdir -p ${dirOf serversFile}
              printf '%s\n' "$new" > ${serversFile}.new
              ${pkgs.coreutils}/bin/mv ${serversFile}.new ${serversFile}
              ${config.systemd.package}/bin/systemctl --no-block restart ${unit}-api.service
            '';
          };
        };
        assertions =
          map (message: {
            assertion = false;
            message = "ingress/${instanceName}: machine '${machine.name}': ${message}";
          })
          (lib.optional (settings.proxies == {}) "the role `reader` has no `proxies` to read"
            ++ lib.optional (cluster.facts == null) "no kube service instance is named '${settings.cluster}' (`cluster`)"
            ++ lib.optional (cluster.facts != null && cluster.apiServers == [] && !byTag) "no server of the cluster '${settings.cluster}' has a known IPv4 address"
            ++ lib.optional (cluster.facts != null && cluster.ca == "") "the CA of the cluster '${settings.cluster}' is not generated yet: run `clan vars generate` for its servers first"
            ++ lib.optional (transportAddresses exports machine.name == [] && !byTag) "the cluster '${settings.cluster}' knows no address of this machine: it has to be a machine of the cluster's tailnet (`headscale`)");
        clan.core.vars.generators = lib.recursiveUpdate (identity.logsGenerator {
          inherit pkgs;
          instance = instanceName;
        }) {${generator}.files.token.restartUnits = ["${unit}-api.service" "ingress-crowdsec.service"];};
        systemd.services."${unit}-api" = apiFront {
          inherit pkgs unit;
          servers = cluster.apiServers;
          port = settings.apiPort;
          ca = pkgs.writeText "${unit}-cluster-ca.crt" cluster.ca;
          serversFile =
            if byTag
            then serversFile
            else null;
          tokenPath = config.clan.core.vars.generators.${generator}.files.token.path;
        };
      };
    };
  };

  roles.bouncer = {
    description = "A machine that drops who a Local API elsewhere has banned, and runs no engine: the servers of a cluster whose proxies a `reader` reads (D253)";
    interface.options = {
      localApi = mkOption {
        type = types.str;
        example = "entry-0";
        description = "The machine with the Local API: any other machine with a role in this instance. While it is away the bans here stay, and no new one arrives.";
      };
    };
    perInstance = {
      exports,
      machine,
      mkExports,
      roles,
      settings,
      ...
    }: {
      exports = mkExports {
        tailnet = crowdsecTailnet {
          inherit exports roles;
          machineName = machine.name;
          inherit (settings) localApi;
        };
      };
    };
  };

  # What one instance cannot see: the machine's instances together, and
  # an endpoint nobody fronts.
  perMachine = {
    instances,
    machine,
    exports,
    ...
  }: {
    nixosModule = let
      entries = lib.filterAttrs (_: i: i.roles ? entry && i.roles.entry.machines ? ${machine.name}) instances;
      settingsOf = i: i.roles.entry.machines.${machine.name}.settings;
      addressesOf = i: let
        s = settingsOf i;
        of = v6: entry:
          if entry == "node"
          then nodeAddress exports machine.name v6
          else entry;
        found = builtins.filter (a: a != null) (map (of false) s.addresses.ipv4 ++ map (of true) s.addresses.ipv6);
      in
        lib.unique (map (a: let
            c = canonical (plain a);
          in
            if c == null
            then a
            else c)
          found);
      behindOf = i: (settingsOf i).behind.instance;
      wideOnes = builtins.attrNames (lib.filterAttrs (_: i: addressesOf i == [] && behindOf i == null) entries);
      holdsFloating = lib.any (value: lib.elem machine.name (value.floating_ip.candidates or [])) (builtins.attrValues (clanLib.selectExports (_: true) exports));
      # An instance behind another one, and what only both together show:
      # the front's packets pass none of the inner one's own rules.
      behindProblems = lib.concatLists (lib.mapAttrsToList (name: i: let
          front = behindOf i;
          inner = settingsOf i;
          outer = settingsOf entries.${front};
          known = ranges inner.trustedProxies;
        in
          if front == null
          then []
          else if front == name
          then ["`behind.instance` of '${name}' is '${name}' itself"]
          else if !(entries ? ${front})
          then ["'${name}' is behind '${front}', which is no instance on this machine"]
          else
            lib.optional (outer.behind.instance != null) "'${name}' is behind '${front}', which is itself behind '${outer.behind.instance}': name that one"
            ++ lib.optional (inner.sources != [] && (outer.sources == [] || lib.subtractLists (ranges inner.sources) (ranges outer.sources) != [])) "'${name}' has `sources`, and '${front}' in front of it lets others in: give '${front}' the same `sources`"
            ++ lib.optional (lib.subtractLists known (ranges outer.trustedProxies) != []) "'${front}' is behind a proxy, and '${name}' behind it would take the proxy for the client: give '${name}' the same `trustedProxies`")
        entries);
      shared = duplicates (lib.concatMap addressesOf (builtins.attrValues entries));
      ownPortsOf = i: let
        s = settingsOf i;
      in
        map toString (builtins.attrValues (traefik.ports {
          base = s.portBase;
          extra = builtins.attrNames s.entryPoints;
        }));
      samePorts = duplicates (lib.concatMap ownPortsOf (builtins.attrValues entries));

      fronts = lib.concatMap (value: let
        e = value.ingress or {};
      in
        lib.optionals ((e.instance or "") != "") ([e.instance] ++ map (t: "tag ${t}") e.tags)) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "ingress") exports));
      orphan = e:
        if e.instance == null && e.tag == null
        then "names no `instance` and no `tag`"
        else if e.instance != null && !lib.elem e.instance fronts
        then "names the instance '${e.instance}', which has no entry machine"
        else if e.instance == null && !lib.elem "tag ${e.tag}" fronts
        then "names the tag '${e.tag}', which no instance carries"
        else null;

      # CrowdSec is the machine's, not an instance's.
      having = role: name: lib.filterAttrs (_: i: (i.roles.${role}.machines or {}) ? ${name}) instances;
      settingsIn = role: name: map (i: i.roles.${role}.machines.${name}.settings) (builtins.attrValues (having role name));
      # who reads logs, and who only drops
      enginesOf = name:
        map (s: s.crowdsec) (settingsIn "entry" name)
        ++ map (s: {
          enable = true;
          inherit (s) localApi never;
          neverFor = {};
          location.enable = false;
          community = {
            enable = false;
            share = false;
          };
        }) (settingsIn "reader" name);
      crowdsecOf = name:
        enginesOf name
        ++ map (s: {
          enable = true;
          inherit (s) localApi;
          never = [];
          neverFor = {};
          location.enable = false;
          community = {
            enable = false;
            share = false;
          };
        }) (settingsIn "bouncer" name);
      # an address as CrowdSec and nftables write it; a network as it is
      plain = a:
        if lib.hasInfix "/" a
        then a
        else let
          c = canonical a;
        in
          if c == null
          then a
          else c;
      hasEngine = name: lib.any (c: c.enable) (enginesOf name);
      readers = having "reader" machine.name;
      readerOf = i: i.roles.reader.machines.${machine.name}.settings;
      choices = lib.unique (map (c: {
        inherit (c) enable;
        # its own, by name or by default
        localApi =
          if c.localApi == null
          then machine.name
          else c.localApi;
      }) (crowdsecOf machine.name));
      protected = lib.any (c: c.enable) (crowdsecOf machine.name);
      apiOf = name: let
        named = lib.findFirst (a: a != null) null (map (c: c.localApi) (crowdsecOf name));
      in
        if named == null
        then name
        else named;
      api = apiOf machine.name;
      entryMachines = lib.unique (lib.concatMap (i: builtins.attrNames (i.roles.entry.machines or {})) (builtins.attrValues instances));
      # with those that read or drop only
      crowdsecMachines = lib.unique (entryMachines ++ lib.concatMap (i: lib.concatMap (role: builtins.attrNames (i.roles.${role}.machines or {})) ["reader" "bouncer"]) (builtins.attrValues instances));
      clients = builtins.filter (name: apiOf name == machine.name && lib.any (c: c.enable) (crowdsecOf name)) crowdsecMachines;
      # A bouncer's key holds its place in the stream of decisions, so each
      # Traefik with the plugin has its own.
      plugins = lib.concatMap (name:
        map (instance: {
          machine = name;
          inherit instance;
        }) (builtins.attrNames (lib.filterAttrs (_: i: let
            c = i.roles.entry.machines.${name}.settings.crowdsec;
          in
            (i.roles.entry.machines or {}) ? ${name} && c.enable && c.remediation == "plugin")
          instances)));
      sshLists = builtins.filter (l: l != null) (map (i: (settingsOf i).hostFirewall.sshSources) (builtins.attrValues entries));
      strangers = builtins.attrNames (lib.filterAttrs (_: i:
          lib.any (named: named != null && !lib.any (role: (role.machines or {}) ? ${named}) (builtins.attrValues i.roles))
          (lib.concatMap (role:
            lib.optional ((i.roles.${role}.machines or {}) ? ${machine.name}) (let
              s = i.roles.${role}.machines.${machine.name}.settings;
            in
              if role == "entry"
              then s.crowdsec.localApi
              else s.localApi)) ["entry" "reader" "bouncer"]))
        instances);
      bouncerOnly = protected && !hasEngine machine.name;
    in {
      imports =
        lib.optional (entries != {}) ({config, ...}: {
          networking.nftables.tables.ingress-host = {
            family = "inet";
            content = import ./host-firewall.nix {
              inherit lib;
              sshSources =
                if sshLists == []
                then null
                else lib.unique (lib.concatLists sshLists);
              sshPorts = lib.optionals config.services.openssh.enable config.services.openssh.ports;
            };
          };
        })
        ++ lib.optional (protected || clients != []) ({
            config,
            lib,
            pkgs,
            ...
          } @ args:
            import ./crowdsec.nix {
              inherit api clients rulesFor pluginGenerator;
              engines = builtins.filter hasEngine clients;
              bouncer = protected;
              clusterLogs =
                lib.mapAttrsToList (name: i: let
                  s = readerOf i;
                  unit = "ingress-logs-${name}";
                  tokenName = "logs-${name}-token";
                in {
                  apiUnit = "${unit}-api.service";
                  inherit tokenName;
                  tokenPath = config.clan.core.vars.generators.${identity.logsGeneratorName name}.files.token.path;
                  proxies = builtins.attrValues s.proxies;
                  # no secret in it: the token is the unit's credential
                  kubeconfig = pkgs.writeText "${unit}.kubeconfig" (builtins.toJSON {
                    apiVersion = "v1";
                    kind = "Config";
                    current-context = "logs";
                    clusters = [
                      {
                        name = "logs";
                        cluster = {
                          server = "https://127.0.0.1:${toString s.apiPort}";
                          tls-server-name = "kubernetes.default.svc";
                          certificate-authority = pkgs.writeText "${unit}-cluster-ca.crt" (clusterOf exports s.cluster).ca;
                        };
                      }
                    ];
                    users = [
                      {
                        name = "logs";
                        user.tokenFile = "/run/credentials/ingress-crowdsec.service/${tokenName}";
                      }
                    ];
                    contexts = [
                      {
                        name = "logs";
                        context = {
                          cluster = "logs";
                          user = "logs";
                        };
                      }
                    ];
                  });
                })
                readers;
              plugins = plugins (lib.unique (clients ++ [machine.name]));
              machine = machine.name;
              apiAddress = transportAddress exports api;
              apiTag =
                if api != machine.name && onTailnet exports api && onTailnet exports machine.name
                then apiTagOf api
                else null;
              userTag =
                if lib.any (name: name != machine.name && onTailnet exports name) clients && onTailnet exports machine.name
                then apiUserTagOf machine.name
                else null;
              clientAddresses = lib.unique (lib.concatMap (transportAddresses exports) (builtins.filter (name: name != machine.name) clients));
              logs = lib.optionals (lib.any (i: (settingsOf i).crowdsec.enable) (builtins.attrValues entries)) (builtins.attrNames entries);
              ssh = lib.any (i: (settingsOf i).crowdsec.ssh.enable) (builtins.attrValues entries);
              exemptPorts = lib.genAttrs ["tcp" "udp"] (protocol: lib.unique (lib.concatMap (i: (settingsOf i).crowdsec.exemptPorts.${protocol}) (builtins.attrValues entries)));
              location = lib.any (c: c.location.enable) (crowdsecOf machine.name);
              # the machine of the Local API may have no `entry` of its own
              community = lib.any (c: c.community.enable) (lib.concatMap crowdsecOf crowdsecMachines);
              share = lib.any (c: c.community.share) (lib.concatMap crowdsecOf crowdsecMachines);
              neverFor = lib.mapAttrs (_: lists: lib.unique (map plain (lib.concatLists lists))) (
                lib.zipAttrs (map (c: c.neverFor) (lib.concatMap crowdsecOf crowdsecMachines))
              );
              failedLogins = let
                tagsHere = lib.concatMap (i: (settingsOf i).tags) (builtins.attrValues entries);
              in
                lib.unique (lib.concatMap (e:
                    map (hostname: {
                      inherit hostname;
                      inherit (e.failedLogin) path status;
                    })
                    e.hostnames)
                  (builtins.filter (e: e.failedLogin != null && (entries ? ${toString e.instance} || lib.elem e.tag tagsHere)) (allEndpoints exports)));
              never = lib.unique (map plain (
                lib.concatMap (transportAddresses exports) (lib.unique (crowdsecMachines ++ [api]))
                # a cluster's servers speak to its proxies from these too
                ++ builtins.filter (a: a != null) (lib.concatMap (name: map (nodeAddress exports name) [false true]) crowdsecMachines)
                # they speak to each other over it, from addresses nobody knows here
                ++ lib.optionals (lib.any (onTailnet exports) crowdsecMachines) tailnetRanges
                ++ lib.concatMap addressesOf (builtins.attrValues entries)
                ++ lib.concatMap (i: lib.concatMap (m: ranges m.settings.trustedProxies) (builtins.attrValues (i.roles.entry.machines or {}))) (builtins.attrValues instances)
                ++ lib.concatMap (c: c.never) (lib.concatMap crowdsecOf crowdsecMachines)
              ));
            }
            args);
      assertions =
        [
          {
            assertion = builtins.length choices < 2;
            message = "ingress: machine '${machine.name}': its instances differ in `crowdsec.enable` or `crowdsec.localApi`, and the machine has one engine: give them the same";
          }
          {
            assertion = strangers == [];
            message = "ingress: machine '${machine.name}': `crowdsec.localApi` of ${quoted strangers} names a machine with no role in that instance: give it one (`backend` is enough)";
          }
          {
            assertion = !bouncerOnly || api != machine.name;
            message = "ingress: machine '${machine.name}': has the role `bouncer` and names itself as `localApi`: name the machine that reads the logs";
          }
          {
            assertion = duplicates (map (i: toString (readerOf i).apiPort) (builtins.attrValues readers)) == [];
            message = "ingress: machine '${machine.name}': two instances with the role `reader` have one `apiPort`: give one another";
          }
          {
            assertion = !protected || apiOf api == api;
            message = "ingress: machine '${machine.name}': `crowdsec.localApi` is '${api}', which itself uses the one of '${apiOf api}': name that one";
          }
          {
            assertion = wideOnes == [] || !holdsFloating;
            message = "ingress: machine '${machine.name}': ${quoted wideOnes} listens on every address, and the machine may hold a floating address: set its `addresses`, or it answers on the machine's own too (D224)";
          }
          {
            assertion = builtins.length (builtins.attrNames entries) < 2 || wideOnes == [];
            message = "ingress: machine '${machine.name}': ${quoted wideOnes} listens on every address and is not the only instance here: set its `addresses`";
          }
          {
            assertion = shared == [];
            message = "ingress: machine '${machine.name}': two instances have the address ${quoted shared}, and both serve ports 80 and 443 on it";
          }
          {
            assertion = samePorts == [];
            message = "ingress: machine '${machine.name}': two instances have Traefik listen on port ${quoted samePorts}: give one another `portBase`";
          }
        ]
        ++ map (problem: {
          assertion = false;
          message = "ingress: machine '${machine.name}': ${problem}";
        })
        behindProblems
        ++ map (e: {
          assertion = orphan e == null;
          message = "ingress: endpoint '${e.name}' of machine '${e.machine}' ${toString (orphan e)}";
        }) (allEndpoints exports);
    };
  };
}
