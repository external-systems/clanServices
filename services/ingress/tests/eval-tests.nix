# nix-unit suite `ingress` (specs/ingress.md §15 steps 2 and 3). Every
# evaluation error has a case that fires and the clean fixture as its
# control: `problems` returns the messages, so a wrong one is seen too.
{
  module,
  netifModule,
  exportInterfaces,
  clanLib,
  lib,
  ...
}: let
  # An app service with an export of its own, as Headscale will have.
  app = {
    _class = "clan.service";
    manifest = {
      name = "app";
      description = "Eval fixture: a service that asks to be fronted";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports.out = ["ingress_backend"];
    };
    roles.server = {
      description = "The fixture's server.";
      interface = {lib, ...}: {
        # as a service that opens its own port
        options.opens = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
        options.endpoint = lib.mkOption {
          type = lib.types.attrsOf lib.types.raw;
          default = {};
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports {
          ingress_backend = {
            opensPorts = settings.opens;
            endpoints.app =
              {
                hostnames = ["app.example.com"];
                port = 8085;
                tag = "public";
              }
              // settings.endpoint;
          };
        };
      };
    };
  };

  # Networks, and who may hold a floating address, as their exports only.
  # One instance is one network.
  networkFixture = {
    _class = "clan.service";
    manifest = {
      name = "network";
      description = "Eval fixture: a network's exports";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports.out = ["node_transport" "private_network" "floating_ip"];
    };
    roles.member = {
      description = "The fixture's member.";
      interface = {lib, ...}: {
        options.exported = lib.mkOption {
          type = lib.types.attrsOf lib.types.raw;
          default = {};
        };
      };
      perInstance = {
        settings,
        mkExports,
        ...
      }: {
        exports = mkExports settings.exported;
      };
    };
  };

  # A cluster and its site, as their exports only.
  kubeFixture = {
    _class = "clan.service";
    manifest = {
      name = "kube";
      description = "Eval fixture: a cluster's exports";
      categories = ["System"];
      readme = "Eval fixture only.";
      exports.out = ["kube_cluster" "node_transport"];
    };
    roles.server = {
      description = "The fixture's server.";
      interface = {lib, ...}: {
        options.member = lib.mkOption {
          type = lib.types.bool;
          default = true;
        };
        # a cluster on a tailnet: no address before its machines run
        options.byTag = lib.mkOption {
          type = lib.types.bool;
          default = false;
        };
        options.pools = lib.mkOption {
          type = lib.types.attrsOf lib.types.raw;
          default = {};
        };
      };
      perInstance = {
        settings,
        machine,
        roles,
        mkExports,
        ...
      }: let
        address = name:
          if settings.byTag
          then null
          else if name == "back"
          then "10.0.0.8"
          else "10.0.0.10";
      in {
        exports = mkExports (
          lib.optionalAttrs (!settings.byTag) {node_transport.ipv4 = address machine.name;}
          // lib.optionalAttrs settings.member {
            kube_cluster = {
              name = "prod";
              inherit (settings) pools;
              members =
                lib.mapAttrs (name: _: {
                  ipv4 = address name;
                  server = true;
                })
                roles.server.machines;
            };
          }
        );
      };
    };
  };

  mkEvaled = instances:
    clanLib.clan {
      self = {};
      directory = ./.;
      inherit exportInterfaces;
      inventory.instances =
        lib.mapAttrs (_: i: {
          module = {
            name = i.service;
            input = "self";
          };
          inherit (i) roles;
        })
        instances;
      machines = lib.genAttrs ["gate" "gate2" "back"] (_: {
        nixpkgs.hostPlatform = "x86_64-linux";
      });
      modules = {
        inherit app;
        kube = kubeFixture;
        network = networkFixture;
        ingress = module;
        netif = netifModule;
      };
    };

  net = {
    service = "netif";
    roles.default.machines = lib.genAttrs ["gate" "gate2"] (name: {
      settings.links.wan = {
        interface = "eth1";
        static.ipv4 = [
          "192.0.2.${
            if name == "gate"
            then "10"
            else "11"
          }/24"
        ];
        gateway.ipv4 = "192.0.2.1";
        ra = false;
      };
    });
  };
  front = settings: machines: {
    service = "ingress";
    roles.entry = {
      settings =
        {
          tags = ["public"];
          acme.email = "admin@example.com";
        }
        // settings;
      machines = lib.genAttrs machines (_: {});
    };
  };
  server = machine: endpoint: {
    service = "app";
    roles.server.machines.${machine}.settings = {inherit endpoint;};
  };
  # an instance's own endpoints, by the role `backend`
  withEndpoints = endpoints: instance:
    instance // {roles = instance.roles // {backend.machines.gate.settings = {inherit endpoints;};};};

  # `back` with the role that opens its ports
  opening = instance: instance // {roles = instance.roles // {backend.machines.back.settings.sources = ["192.0.2.10"];};};

  messages = instances: machine:
    map (a: a.message) (builtins.filter (a: !a.assertion && lib.hasPrefix "ingress" a.message)
      (mkEvaled instances).config.nixosConfigurations.${machine}.config.assertions);
  # the one message, or all of them when it is not one
  fires = needle: instances: let
    found = messages instances "gate";
  in {
    expr =
      if builtins.length found == 1 && lib.hasInfix needle (builtins.head found)
      then "fired"
      else found;
    expected = "fired";
  };
  # one of the messages of another machine
  firesOn = machine: needle: instances: {
    expr = lib.any (lib.hasInfix needle) (messages instances machine);
    expected = true;
  };
  clean = instances: {
    expr = messages instances "gate";
    expected = [];
  };

  base = {
    front = front {} ["gate"];
    app = server "gate" {};
  };

  # `gate` reads the proxies of a cluster `back` is the server of
  guarded = {
    prod = {
      service = "kube";
      roles.server.machines = {
        back = {};
        gate.settings.member = false;
      };
    };
    guard = {
      service = "ingress";
      roles = {
        reader.machines.gate.settings = {
          cluster = "prod";
          proxies.web = {
            namespace = "gateway";
            selector = "component=proxy";
          };
        };
        bouncer.machines.back.settings.localApi = "gate";
      };
    };
  };

  member = exported: {
    service = "network";
    roles.member.machines = lib.mapAttrs (_: e: {settings.exported = e;}) exported;
  };
  ends = f:
    member (lib.mapAttrs f {
      gate = 10;
      back = 8;
    });
  home = ends (_: n: {
    node_transport = {
      ipv4 = "10.1.0.${toString n}";
      interfaces.lan0.mtu = 1500;
      directRoutingDevice = "lan0";
    };
  });
  mesh = interface: net:
    ends (_: n: {
      private_network = {
        inherit interface;
        ipv6 = "fd00:${toString net}::${toString n}";
      };
    });
  tailnet = ends (name: _: {
    private_network = {
      interface = "tailscale0";
      hostname = "${name}.tail.example";
    };
  });
  # a service on `back` that opens its own port, fronted by `gate`: what
  # is wrong, what Traefik dials, what a backend there would open, and
  # whether the entry machine keeps it on that network
  over = networks: endpoint: let
    instances =
      networks
      // {
        front = front {} ["gate"];
        app = {
          service = "app";
          roles.server.machines.back.settings = {
            opens = true;
            inherit endpoint;
          };
        };
      };
    evaled = mkEvaled instances;
    gate = evaled.config.nixosConfigurations.gate.config;
    route = builtins.fromJSON gate.environment.etc."ingress/front/backend-app.yaml".source.text;
    inherit ((import ../networks.nix {inherit clanLib lib;}).opening {
      inherit (evaled.config) exports;
      machine = "back";
      others = ["gate"];
      name = "app";
      endpoints = [
        {
          port = 8085;
          protocol = "http";
          address = null;
          network = endpoint.network or null;
        }
      ];
    }) rows;
  in {
    problems = messages instances "gate";
    dials = lib.concatMap (s: map (x: x.url) s.loadBalancer.servers) (lib.attrValues route.http.services);
    opens = lib.concatStringsSep "|" rows;
    keeps = lib.hasInfix "oifname != " gate.networking.nftables.tables.ingress-front.content;
  };
  kube = machines: member: {
    service = "kube";
    roles.server = {
      settings = {inherit member;};
      machines = lib.genAttrs machines (_: {});
    };
  };
  pem = "-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n";
  wild = {
    hostname = "*.k8s.example.com";
    secret = "wild-tls";
  };
  whole = {
    kind = "cluster";
    namespaces = ["web"];
  };
  clustered = settings:
    base
    // {
      prod = kube ["back"] true;
      site = kube ["gate"] false;
      front = front ({
          cluster = "prod";
          scope.namespaces = ["web"];
          gateway.listeners = {inherit wild;};
        }
        // settings) ["gate"];
    };
  # `inner` has no address: `front` hands its names on
  behind = outer: inner:
    base
    // {
      front = front ({addresses.ipv4 = ["192.0.2.10"];} // outer) ["gate"];
      inner =
        withEndpoints {
          inside = {
            hostnames = ["in.example.com"];
            port = 8099;
          };
        } (front ({
            tags = [];
            portBase = 28000;
            http3.enable = false;
            certificates.default = "var";
            behind = {
              instance = "front";
              hostnames = ["*.apps.example.com"];
            };
          }
          // inner) ["gate"]);
    };
  evaled = mkEvaled base;
  exported = interface: evaluated: machine:
    lib.concatMap (value: lib.optional ((value.${interface} or null) != null) value.${interface})
    (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "ingress" && scope.machineName == machine) evaluated.config.exports));
in {
  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [evaled.config.nixosConfigurations.gate.config];

  # An entry and an app on one machine: no netif, no site, no cluster
  # (D208).
  test_oneMachineIsWhole = clean base;

  # Not whole yet, and the service says so.
  test_saysItIsInDevelopment = {
    expr = lib.any (lib.hasInfix "in development") evaled.config.nixosConfigurations.gate.config.warnings;
    expected = true;
  };

  # The clan CLI reads every leaf of every export.
  test_exportsDeepEvaluate = {
    expr = builtins.deepSeq (builtins.attrValues evaled.config.exports) true;
    expected = true;
  };

  test_exportsNamesAndTargets = {
    expr = let
      instances =
        base
        // {
          inherit net;
          front =
            withEndpoints {
              site = {
                hostnames = ["www.example.com"];
                port = 80;
              };
            } (front {
              addresses = {
                ipv4 = ["node"];
                ipv6 = ["2001:db8::a"];
              };
              dns.zones."example.com".proxied = true;
            } ["gate"]);
        };
    in
      map (e: {inherit (e) instance hostnames dns;})
      (builtins.filter (e: e.instance != "") (exported "ingress" (mkEvaled instances) "gate"));
    expected = [
      {
        instance = "front";
        hostnames = ["app.example.com" "www.example.com"];
        dns = {
          zones."example.com" = {
            names = ["*" "@"];
            proxied = true;
          };
          targets = {
            ipv4 = [
              {
                kind = "node";
                address = "192.0.2.10";
              }
            ];
            ipv6 = [
              {
                kind = "address";
                address = "2001:db8::a";
              }
            ];
          };
        };
      }
    ];
  };

  # --- addresses
  test_nodeWithoutNetif = fires "no static address of that family" (base // {front = front {addresses.ipv4 = ["node"];} ["gate"];});
  test_nodeWithNetif = clean (base
    // {
      inherit net;
      front = front {addresses.ipv4 = ["node"];} ["gate"];
    });
  test_badAddress4 = fires "no IPv4 address" (base // {front = front {addresses.ipv4 = ["2001:db8::a"];} ["gate"];});
  test_badAddress6 = fires "no IPv6 address" (base // {front = front {addresses.ipv6 = ["2001:db8::/64"];} ["gate"];});

  # --- several instances on one machine
  test_twoInstancesOneAddress = fires "two instances have the address" (base
    // {
      # one address, two spellings
      front = front {addresses.ipv6 = ["2001:db8::a"];} ["gate"];
      second = front {
        tags = [];
        portBase = 20000;
        addresses.ipv6 = ["2001:db8:0:0::A"];
      } ["gate"];
    });
  test_twoInstancesOneWide = fires "listens on every address" (base
    // {
      second = front {
        tags = [];
        portBase = 20000;
        addresses.ipv6 = ["2001:db8::b"];
      } ["gate"];
    });
  test_twoInstancesTwoAddresses = clean (base
    // {
      front = front {addresses.ipv6 = ["2001:db8::a"];} ["gate"];
      second = front {
        tags = [];
        portBase = 20000;
        addresses.ipv6 = ["2001:db8::b"];
      } ["gate"];
    });

  # --- layer 4: one port number on two addresses (D209)
  test_onePortTwoAddresses = clean (base
    // {
      front = front {
        addresses.ipv6 = ["2001:db8::a" "2001:db8::b"];
        entryPoints = {
          a = {
            port = 5432;
            addresses = ["2001:db8::a"];
          };
          b = {
            port = 5432;
            addresses = ["2001:db8::b"];
          };
        };
      } ["gate"];
    });
  test_onePortOneAddress = fires "two entry points listen on tcp 5432" (base
    // {
      front = front {
        addresses.ipv6 = ["2001:db8::a" "2001:db8::b"];
        entryPoints = {
          a = {
            port = 5432;
            addresses = ["2001:db8::a"];
          };
          b = {
            port = 5432;
            addresses = ["2001:db8::a"];
          };
        };
      } ["gate"];
    });
  test_tcpAndUdpShareAPort = clean (base
    // {
      front = front {
        entryPoints = {
          a.port = 53;
          b = {
            port = 53;
            protocol = "udp";
          };
        };
      } ["gate"];
    });
  test_entryPointForeignAddress = fires "not in the instance's `addresses`" (base
    // {
      front = front {
        addresses.ipv6 = ["2001:db8::a"];
        entryPoints.a = {
          port = 5432;
          addresses = ["2001:db8::c"];
        };
      } ["gate"];
    });
  test_entryPointTakes443 = fires "two entry points listen on tcp 443" (base // {front = front {entryPoints.a.port = 443;} ["gate"];});
  test_entryPointBuiltInName = fires "name of a built-in one" (base // {front = front {entryPoints.web.port = 8080;} ["gate"];});

  # Traefik's own ports of two instances
  test_onePortBaseTwice = fires "give one another `portBase`" (base
    // {
      front = front {addresses.ipv6 = ["2001:db8::a"];} ["gate"];
      second = front {
        tags = [];
        addresses.ipv6 = ["2001:db8::b"];
      } ["gate"];
    });

  # --- middlewares (D213)
  test_unknownMiddleware = fires "which the instance does not define" (base // {app = server "gate" {middlewares = ["login"];};});
  test_middlewareOfNix = clean (base
    // {
      front = front {middlewares.login.basicAuth.usersFile = "/run/x";} ["gate"];
      app = server "gate" {middlewares = ["login"];};
    });
  test_endpointNamesClusterObject = fires "of another provider" (base // {app = server "gate" {middlewares = ["apps-login@kubernetescrd"];};});
  test_chainNamesClusterObject = fires "a host site would stop with the cluster" (base // {front = front {middlewares.all.chain.middlewares = ["apps-login@kubernetescrd"];} ["gate"];});
  test_middlewareOnPassthrough = fires "HTTP that Traefik terminates only" (base
    // {
      front = front {middlewares.login.basicAuth.usersFile = "/run/x";} ["gate"];
      app = server "gate" {
        tls = "passthrough";
        middlewares = ["login"];
      };
    });
  test_oneNameTwoSettings = fires "one name is one backend" (base
    // {
      front = opening (front {} ["gate"]);
      app = {
        service = "app";
        roles.server.machines = {
          gate = {};
          back.settings.endpoint = {
            address = "192.0.2.20";
            healthPath = "/health";
          };
        };
      };
    });

  # --- logins and the dashboard
  test_loginIsAMiddleware = clean (base
    // {
      front = front {logins.staff = {};} ["gate"];
      app = server "gate" {middlewares = ["staff"];};
    });
  test_dashboard = clean (base
    // {
      front = front {
        dashboard = {
          enable = true;
          hostname = "traefik.example.com";
        };
      } ["gate"];
    });
  test_dashboardWithoutHostname = fires "needs `dashboard.hostname`" (base // {front = front {dashboard.enable = true;} ["gate"];});
  test_dashboardUnknownLogin = fires "which `logins` does not have" (base
    // {
      front = front {
        dashboard = {
          enable = true;
          hostname = "traefik.example.com";
          login = "staff";
        };
      } ["gate"];
    });
  test_dashboardTakesASite = fires "a hostname of its own" (base
    // {
      front = front {
        dashboard = {
          enable = true;
          hostname = "app.example.com";
        };
      } ["gate"];
    });
  test_loginAndMiddlewareOneName = fires "one name is one middleware" (base
    // {
      front = front {
        logins.staff = {};
        middlewares.staff.headers.stsSeconds = 1;
      } ["gate"];
    });
  # The instance's limit is the first thing a request meets, before a
  # login: a password costs a bcrypt.
  test_rateLimitComesFirst = {
    expr = let
      gate =
        (mkEvaled (base
          // {
            front = front {
              limits.rate = {
                average = 10;
                burst = 20;
              };
              dashboard = {
                enable = true;
                hostname = "traefik.example.com";
              };
            } ["gate"];
          })).config.nixosConfigurations.gate.config;
      read = file: builtins.fromJSON gate.environment.etc."ingress/front/${file}.yaml".source.text;
      firsts = file: lib.unique (map (r: builtins.head r.middlewares) (builtins.attrValues (read file).http.routers));
    in {
      site = firsts "backend-app";
      dashboard = firsts "dashboard";
      limit = (read "instance").http.middlewares.instance-rate.rateLimit;
    };
    expected = {
      site = ["instance-rate@file"];
      dashboard = ["instance-rate@file"];
      limit = {
        average = 10;
        burst = 20;
        period = "1s";
        sourceCriterion.ipStrategy.ipv6Subnet = 64;
      };
    };
  };
  # --- CrowdSec (D187, D195): the machine's, not an instance's
  test_crowdsecIsOnAndReadsEveryInstance = {
    expr = let
      gate =
        (mkEvaled (base
          // {
            front = front {addresses.ipv4 = ["192.0.2.10"];} ["gate"];
            second = front {
              tags = [];
              portBase = 28000;
              addresses.ipv4 = ["192.0.2.12"];
            } ["gate"];
          })).config.nixosConfigurations.gate.config;
    in {
      units = lib.all (u: gate.systemd.services ? ${u}) ["ingress-crowdsec" "ingress-bans" "ingress-bouncer"];
      after = builtins.filter (lib.hasPrefix "ingress-") gate.systemd.services.ingress-crowdsec.after;
    };
    expected = {
      units = true;
      after = ["ingress-front.service" "ingress-second.service"];
    };
  };
  # The Central API is asked by the machine with the Local API, on request
  test_crowdsecCommunity = {
    expr = let
      joins = settings: (mkEvaled (base // {front = front settings ["gate"];})).config.nixosConfigurations.gate.config.systemd.services ? ingress-crowdsec-community;
    in [(joins {}) (joins {crowdsec.community.enable = true;})];
    expected = [false true];
  };
  test_crowdsecShareAlone = {
    expr = lib.any (lib.hasInfix "`crowdsec.community.share` has no effect") (messages (base // {front = front {crowdsec.community.share = true;} ["gate"];}) "gate");
    expected = true;
  };
  test_crowdsecOff = {
    expr = (mkEvaled (base // {front = front {crowdsec.enable = false;} ["gate"];})).config.nixosConfigurations.gate.config.systemd.services ? ingress-bouncer;
    expected = false;
  };
  # The journal is read on request (D285). Which ports a ban leaves open
  # (D286) is in a file, for the VM suites (IC04, HF11, HF14).
  test_crowdsecSsh = {
    expr = let
      journal = crowdsec: let
        gate = (mkEvaled (base // {front = front {inherit crowdsec;} ["gate"];})).config.nixosConfigurations.gate.extendModules {modules = [{services.openssh.enable = true;}];};
      in
        lib.elem "systemd-journal" gate.config.systemd.services.ingress-crowdsec.serviceConfig.SupplementaryGroups;
    in [(journal {}) (journal {ssh.enable = true;})];
    expected = [false true];
  };
  test_crowdsecSshAlone = {
    expr = lib.any (lib.hasInfix "`crowdsec.ssh.enable` has no effect") (messages (base
      // {
        front = front {
          crowdsec = {
            enable = false;
            ssh.enable = true;
          };
        } ["gate"];
      }) "gate");
    expected = true;
  };
  test_crowdsecSshWithoutSshd = {
    expr = lib.any (lib.hasInfix "reads sshd's journal") (messages (base // {front = front {crowdsec.ssh.enable = true;} ["gate"];}) "gate");
    expected = true;
  };
  test_crowdsecDiffers = fires "its instances differ in `crowdsec.enable`" (base
    // {
      front = front {addresses.ipv4 = ["192.0.2.10"];} ["gate"];
      second = front {
        tags = [];
        portBase = 28000;
        addresses.ipv4 = ["192.0.2.12"];
        crowdsec.enable = false;
      } ["gate"];
    });
  # --- a failed login that is no error to HTTP (D315)
  test_failedLoginOfAPassthrough = fires "has a `failedLogin`" (base
    // {
      app = server "gate" {
        tls = "passthrough";
        protocol = "https";
        failedLogin = {
          path = "/login";
          status = 200;
        };
      };
    });
  test_failedLoginIsTaken = clean (base
    // {
      app = server "gate" {
        failedLogin = {
          path = "/login";
          status = 200;
        };
      };
    });
  # --- a backend on the tailnet knows its entry machine by tag (D315)
  test_backendRoleOverTheTailnet = {
    expr = let
      instances =
        base
        // {
          net = tailnet;
          front = lib.recursiveUpdate (front {} ["gate"]) {roles.backend.machines.back = {};};
          app = server "back" {};
        };
      evaled = mkEvaled instances;
      tags = machine: lib.concatMap (t: t.tags) (exported "tailnet" evaled machine);
      tables = machine: evaled.config.nixosConfigurations.${machine}.config.networking.nftables.tables;
    in {
      problems = messages instances "gate" ++ messages instances "back";
      entry = tags "gate";
      backend = tags "back";
      closed = lib.hasInfix ''iifname "tailscale0" tcp dport { 8085 } ip saddr != @entries4 counter drop'' (tables "back").ingress-entries-front.content;
      # the entry's own sites are on loopback: no table
      none = (tables "gate") ? ingress-entries-front;
    };
    expected = {
      problems = [];
      entry = ["tag:ingress-entry-front"];
      backend = ["tag:ingress-backend-back"];
      closed = true;
      none = false;
    };
  };
  # --- proxies in a cluster (D253): one machine reads, others only drop
  test_readerAndBouncer = {
    expr = let
      evaled = (mkEvaled guarded).config.nixosConfigurations;
      units = name: lib.filter (u: lib.hasPrefix "ingress-" u) (builtins.attrNames evaled.${name}.config.systemd.services);
    in {
      reader = units "gate";
      bouncer = units "back";
      login = evaled.gate.config.systemd.services.ingress-crowdsec.serviceConfig.LoadCredential != [];
      # `back` drops, so the Local API knows its key and not its password
      ofBack = map (c: builtins.head (lib.splitString ":" c)) (builtins.filter (lib.hasPrefix "back-") evaled.gate.config.systemd.services.ingress-crowdsec.serviceConfig.LoadCredential);
      cscli = lib.any (p: lib.hasPrefix "ingress-cscli" (p.name or "")) evaled.back.config.environment.systemPackages;
    };
    expected = {
      reader = ["ingress-bans" "ingress-bouncer" "ingress-crowdsec" "ingress-logs-guard-api"];
      bouncer = ["ingress-bans" "ingress-bouncer"];
      login = true;
      ofBack = ["back-bouncer-key"];
      cscli = false;
    };
  };
  # D294: on a tailnet nobody knows an address before the machines run
  test_guardOverATailnet = {
    expr = let
      instances = lib.recursiveUpdate guarded {
        net = tailnet;
        prod.roles.server.settings.byTag = true;
      };
      evaled = (mkEvaled instances).config.nixosConfigurations;
      unit = name: service: evaled.${name}.config.systemd.services.${service};
      queries = name: lib.mapAttrs (_: query: {inherit (query) tags required;}) evaled.${name}.config.clanServices.tailnetPeers.queries;
    in {
      problems = map (name: messages instances name) ["gate" "back"];
      reader = queries "gate";
      bouncer = queries "back";
      env = (unit "back" "ingress-bouncer").serviceConfig.EnvironmentFile;
      waits = map (lib.elem "tailnet-peers.service") [
        (unit "back" "ingress-bouncer").after
        (unit "gate" "ingress-logs-guard-api").after
      ];
      opens = lib.hasInfix ''iifname "tailscale0" ip saddr 100.64.0.0/10 tcp dport 17990 accept'' evaled.gate.config.networking.firewall.extraInputRules;
      only = lib.hasInfix "tcp dport 17990 ip saddr != @users4 counter drop" evaled.gate.config.networking.nftables.tables.ingress-crowdsec-users.content;
      closed = lib.hasInfix "17990" evaled.back.config.networking.firewall.extraInputRules;
    };
    expected = {
      problems = [[] []];
      reader = {
        ingress-logs-guard = {
          tags = ["tag:prod-server"];
          required = false;
        };
        ingress-crowdsec-users = {
          tags = ["tag:crowdsec-user-gate"];
          required = false;
        };
      };
      only = true;
      bouncer.ingress-crowdsec-api = {
        tags = ["tag:crowdsec-api-gate"];
        required = false;
      };
      env = "/run/ingress-crowdsec-api/env";
      waits = [true true];
      opens = true;
      closed = false;
    };
  };
  test_readerWithoutCluster = fires "no kube service instance is named 'other'" (lib.recursiveUpdate guarded {guard.roles.reader.machines.gate.settings.cluster = "other";});
  test_readerWithoutProxies = fires "has no `proxies` to read" (guarded // {guard = guarded.guard // {roles = guarded.guard.roles // {reader.machines.gate.settings.cluster = "prod";};};});
  test_bouncerOfItself = firesOn "back" "names itself as `localApi`" (lib.recursiveUpdate guarded {guard.roles.bouncer.machines.back.settings.localApi = "back";});
  test_bouncerOfAStranger = firesOn "back" "names a machine with no role in that instance" (lib.recursiveUpdate guarded {guard.roles.bouncer.machines.back.settings.localApi = "gate2";});
  test_localApiHasNoRole = {
    expr = lib.any (lib.hasInfix "names a machine with no role in that instance") (messages (base // {front = front {crowdsec.localApi = "back";} ["gate"];}) "gate");
    expected = true;
  };
  test_localApiWithNoAddress = {
    expr = lib.any (lib.hasInfix "no address of 'gate2', which runs CrowdSec's Local API") (messages (base // {front = front {crowdsec.localApi = "gate2";} ["gate" "gate2"];}) "gate");
    expected = true;
  };

  test_reservedMiddlewareName = fires "is a middleware of the service itself" (base // {front = front {middlewares.instance-rate.headers.stsSeconds = 1;} ["gate"];});

  # The password stays with the operator; the machine gets the hash, and
  # no router leads to the API without the login.
  test_loginDeploysTheHashOnly = {
    expr = let
      gate =
        (mkEvaled (base
          // {
            front = front {
              dashboard = {
                enable = true;
                hostname = "traefik.example.com";
              };
            } ["gate"];
          })).config.nixosConfigurations.gate.config;
      inherit (gate.clan.core.vars.generators.ingress-front-login-admin) files;
      # the value it is rendered from: the check cannot build a file
      routes = builtins.fromJSON gate.environment.etc."ingress/front/dashboard.yaml".source.text;
    in {
      password = files.password.deploy;
      hash = files.users.deploy;
      last = lib.last routes.http.routers.dashboard.middlewares;
    };
    expected = {
      password = false;
      hash = true;
      last = "admin@file";
    };
  };

  # --- what is rendered
  # An exact name wins over a wildcard and a longer path over a shorter
  # one, whatever the length of the rules.
  test_routerPriorities = {
    expr = let
      t = import ../traefik.nix {inherit lib;};
      of = hostname: path:
        (builtins.head (builtins.attrValues
          (t.backend {
            name = "x";
            servers = [];
            tlsOf = _: {};
            endpoint = {
              inherit path;
              hostnames = [hostname];
              protocol = "http";
              tls = "terminate";
              healthPath = null;
              proxyProtocol = null;
              middlewares = [];
            };
          })
          .http
          .routers))
        .priority;
    in
      of "a.example.com" "/" > of "*.a-very-long-name.example.com" "/files/" && of "a.example.com" "/files/" > of "a.example.com" "/";
    expected = true;
  };

  # --- certificates (D211)
  test_noCertificateSource = fires "no certificate for 'app.example.com'" (base // {front = front {acme = null;} ["gate"];});
  test_certificateFromVar = clean (base
    // {
      front = front {
        acme = null;
        certificates.names."*.example.com" = "var";
      } ["gate"];
    });
  test_wildcardOverPort443 = fires "no wildcard certificate" (base // {front = front {certificates.names."*.example.com" = "acme";} ["gate"];});
  test_wildcardByDns = clean (base
    // {
      front = front {
        acme = {
          email = "admin@example.com";
          challenge = "dns";
          dnsProvider = "cloudflare";
        };
        certificates.names."*.example.com" = "acme";
      } ["gate"];
    });
  # D258
  test_httpBesideCluster = fires "would take cert-manager's path" (clustered {
    acme = {
      email = "admin@example.com";
      challenge = "http";
    };
  });
  test_dnsWithoutProvider = fires "needs `acme.dnsProvider`" (base
    // {
      front = front {
        acme = {
          email = "admin@example.com";
          challenge = "dns";
        };
      } ["gate"];
    });
  # --- backends
  test_noPort = fires "has no port" (base // {app = server "gate" {port = 0;};});
  test_noHostname = fires "has no hostname" (base // {app = server "gate" {hostnames = [];};});
  test_unknownTag = fires "names the tag 'inside'" (base // {app = server "gate" {tag = "inside";};});
  test_unknownInstance = fires "names the instance 'other'" (base
    // {
      app = server "gate" {
        tag = null;
        instance = "other";
      };
    });
  test_nobodyNamed = fires "names no `instance` and no `tag`" (base // {app = server "gate" {tag = null;};});
  test_instanceAndTag = fires "names an instance and a tag" (base // {app = server "gate" {instance = "front";};});
  test_unreachable = fires "no address this one can dial" (base
    // {
      front = opening (front {} ["gate"]);
      app = server "back" {};
    });
  test_reachableByAddress = clean (base
    // {
      front = opening (front {} ["gate"]);
      app = server "back" {address = "192.0.2.20";};
    });
  test_portNobodyOpens = fires "only the role `backend` opens" (base // {app = server "back" {address = "192.0.2.20";};});
  test_slowUpload = fires "raise `limits.timeouts.read`" (base // {app = server "gate" {readTimeout = 1800;};});
  test_slowUploadAllowed = clean (base
    // {
      front = front {limits.timeouts.read = 1800;} ["gate"];
      app = server "gate" {readTimeout = 1800;};
    });
  test_twoBackendsOnePlace = fires "two backends want app.example.com/" (base
    // {
      front = withEndpoints {
        other = {
          hostnames = ["app.example.com"];
          port = 81;
        };
      } (front {} ["gate"]);
    });
  test_twoBackendsTwoPaths = clean (base
    // {
      front = withEndpoints {
        files = {
          hostnames = ["app.example.com"];
          path = "/files/";
          port = 81;
        };
      } (front {} ["gate"]);
    });

  # --- the network of a backend on another machine (§7.2, D223)
  test_siteIsTheDefault = {
    expr = over {
      inherit home;
      vpn = mesh "mesh" 5;
    } {};
    expected = {
      problems = [];
      dials = ["http://10.1.0.8:8085"];
      opens = ''iifname { "lan0" } ip saddr { 10.1.0.10 } tcp dport 8085 accept'';
      keeps = true;
    };
  };
  test_theOneVpn = {
    expr = over {vpn = mesh "mesh" 5;} {};
    expected = {
      problems = [];
      dials = ["http://[fd00:5::8]:8085"];
      opens = ''iifname { "mesh" } ip6 saddr { fd00:5::10 } tcp dport 8085 accept'';
      keeps = true;
    };
  };
  test_aNamedNetworkWins = {
    expr =
      (over {
        inherit home;
        vpn = mesh "mesh" 5;
      } {network = "vpn";}).dials;
    expected = ["http://[fd00:5::8]:8085"];
  };
  test_aTailnetByName = {
    expr = over {tail = tailnet;} {};
    expected = {
      problems = [];
      dials = ["http://back.tail.example:8085"];
      opens = ''iifname { "tailscale0" } tcp dport 8085 accept'';
      # its address is known at run time only
      keeps = false;
    };
  };
  test_twoVpns = {
    expr =
      map (lib.hasInfix "shares the networks 'one', 'two' with 'gate': name one")
      (over {
        one = mesh "one" 5;
        two = mesh "two" 6;
      } {}).problems;
    expected = [true];
  };
  test_aNetworkItIsNotIn = {
    expr = map (lib.hasInfix "names the network 'gone', which 'gate', 'back' is not in") (over {inherit home;} {network = "gone";}).problems;
    expected = [true];
  };
  test_noNetwork = {
    expr = map (lib.hasInfix "shares no private network with 'gate'") (over {} {}).problems;
    expected = [true];
  };
  test_floatingNeedsAddresses = fires "the machine may hold a floating address" (base // {vip = member {gate.floating_ip.candidates = ["gate" "back"];};});
  test_floatingWithAddresses = clean (base
    // {
      front = front {addresses.ipv4 = ["192.0.2.10"];} ["gate"];
      vip = member {gate.floating_ip.candidates = ["gate" "back"];};
    });

  # one endpoint on two machines is one backend with two servers
  test_oneBackendTwoServers = clean (base
    // {
      front = opening (front {} ["gate"]);
      app = {
        service = "app";
        roles.server.machines = {
          gate = {};
          back.settings.endpoint.address = "192.0.2.20";
        };
      };
    });
  test_passthroughBesideTerminated = fires "passed through by one backend and terminated for another" (base
    // {
      front = withEndpoints {
        other = {
          hostnames = ["app.example.com"];
          path = "/files/";
          port = 81;
        };
      } (front {} ["gate"]);
      app = server "gate" {tls = "passthrough";};
    });
  test_layer4WithoutEntryPoint = fires "names no `entryPoint`" (base
    // {
      app = server "gate" {
        protocol = "tcp";
        hostnames = [];
      };
    });
  test_layer4UnknownEntryPoint = fires "which the instance does not declare" (base
    // {
      app = server "gate" {
        protocol = "tcp";
        hostnames = [];
        entryPoint = "db";
      };
    });
  test_layer4 = clean (base
    // {
      front = front {entryPoints.db.port = 5432;} ["gate"];
      app = server "gate" {
        protocol = "tcp";
        hostnames = [];
        entryPoint = "db";
      };
    });
  test_proxyProtocolOnHttp = fires "sets `proxyProtocol`" (base
    // {
      app = server "gate" {proxyProtocol = 2;};
    });
  test_proxyProtocolOnUdp = fires "sets `proxyProtocol`" (base
    // {
      front = front {
        entryPoints.db = {
          port = 5432;
          protocol = "udp";
        };
      } ["gate"];
      app = server "gate" {
        protocol = "udp";
        hostnames = [];
        entryPoint = "db";
        proxyProtocol = 2;
      };
    });
  test_proxyProtocolOnTcp = clean (base
    // {
      front = front {entryPoints.db.port = 5432;} ["gate"];
      app = server "gate" {
        protocol = "tcp";
        hostnames = [];
        entryPoint = "db";
        proxyProtocol = 2;
      };
    });
  # --- step 8: one cluster
  test_cluster = clean (clustered {});
  test_clusterStatic = let
    unit = (mkEvaled (clustered {limits.rate.average = 50;})).config.nixosConfigurations.gate.config;
  in {
    expr = {
      credential = lib.any (lib.hasPrefix "cluster-token:") unit.systemd.services.ingress-front.serviceConfig.LoadCredential;
      front = unit.systemd.services ? ingress-front-api;
      inherit (unit.clan.core.vars.generators."ingress-front-token") share;
    };
    expected = {
      credential = true;
      front = true;
      share = true;
    };
  };
  # Port 80 (D229): the issuer's path stays open where a cluster may order
  # over HTTP, and nowhere else.
  test_httpChallenge = let
    open = instances: (mkEvaled instances).config.nixosConfigurations.gate.config.environment.etc ? "ingress/front/redirect.yaml";
  in {
    expr = {
      cluster = open (clustered {});
      hostOnly = open base;
      behindCdn = open (clustered {
        clientAuth = {
          mode = "require";
          ca = pem;
        };
      });
    };
    expected = {
      cluster = true;
      hostOnly = false;
      behindCdn = false;
    };
  };
  test_clusterExport = {
    expr = let
      found = builtins.head (exported "ingress" (mkEvaled (clustered {})) "gate");
    in {
      inherit (found) cluster scope namespaces gateway providers sites;
      wild = lib.elem "*.k8s.example.com" found.hostnames;
    };
    expected = {
      cluster = "prod";
      scope = "namespaces";
      namespaces = ["web"];
      gateway = {
        enable = true;
        namespace = "web";
        httpPort = 18000;
        httpsPort = 18443;
        annotations = {};
        listeners.wild =
          wild
          // {
            tls = "terminate";
            certificate = "cluster";
            ownPort = 18443;
          };
        reservedPorts = [18000 18443];
      };
      providers.crd = true;
      # what is the machine's own, not the listener's name
      sites = {
        hostnames = ["app.example.com"];
        freeEntryPoints = {
          tcp = [];
          udp = [];
        };
      };
      wild = true;
    };
  };
  test_noClusterNoFront = {
    expr = let
      unit = evaled.config.nixosConfigurations.gate.config;
    in [(unit.systemd.services ? ingress-front-api) (unit.clan.core.vars.generators ? ingress-front-token)];
    expected = [false false];
  };
  test_scopeWithoutCluster = fires "`scope.namespaces` is set without a `cluster`" (base // {front = front {scope.namespaces = ["web"];} ["gate"];});
  test_scopeKindWithoutCluster = fires "`scope.kind` is set without a `cluster`" (base // {front = front {scope.kind = "cluster";} ["gate"];});
  test_wholeCluster = clean (clustered {scope = whole;});
  test_wholeClusterNoNamespace = fires "would read no certificate" (clustered {
    scope = {
      kind = "cluster";
      namespaces = [];
    };
    gateway.listeners = {};
  });
  # The cluster's side: no right to Secrets outside the named namespaces,
  # and which admission policies leave a namespace out (§6.6)
  test_clusterObjects = {
    expr = let
      kube = import ../../../lib/kube-cluster/ingress.nix {inherit lib;};
      of = settings: let
        objects = kube.objects {
          instances = kube.resolve {
            inherit clanLib;
            inherit ((mkEvaled (clustered settings)).config) exports;
            clusterName = "prod";
          };
          labels = {};
        };
        kind = name: builtins.filter (o: o.kind == name) objects;
        reading = map (o: o.metadata.name) (builtins.filter (o: lib.any (r: lib.elem "secrets" r.resources) o.rules) (kind "ClusterRole"));
      in {
        everywhere = builtins.filter (o: lib.elem o.roleRef.name reading) (kind "ClusterRoleBinding");
        inNamed = map (o: o.metadata.namespace) (builtins.filter (o: lib.elem o.roleRef.name reading) (kind "RoleBinding"));
        listeners = (builtins.head (kind "Gateway")).spec ? allowedListeners;
        byLabel = map (o: lib.removePrefix "clan-ingress-front-" o.metadata.name) (builtins.filter (o: o.spec ? matchResources) (kind "ValidatingAdmissionPolicyBinding"));
      };
    in {
      named = removeAttrs (of {}) ["byLabel"];
      whole = of {scope = whole;};
    };
    expected = {
      named = {
        everywhere = [];
        inNamed = ["web"];
        listeners = false;
      };
      whole = {
        everywhere = [];
        inNamed = ["web"];
        listeners = true;
        byLabel = ["tlsoptions" "tlsstores"];
      };
    };
  };
  test_clusterUnknown = fires "no kube service instance is named 'other'" (clustered {cluster = "other";});
  test_clusterNoNamespace = fires "`scope.namespaces` is empty" (clustered {
    scope.namespaces = [];
    gateway.listeners = {};
  });
  test_clusterKubeSystem = fires "which is the cluster's own" (clustered {scope.namespaces = ["web" "kube-system"];});
  test_clusterGatewayNamespace = fires "is not in `scope.namespaces`" (clustered {
    gateway = {
      namespace = "elsewhere";
      listeners = {inherit wild;};
    };
  });
  test_clusterNoSecret = fires "ends TLS and names no `secret`" (clustered {gateway.listeners.wild.hostname = "*.k8s.example.com";});
  test_clusterPassthroughUnderWildcard = fires "(D206)" (clustered {
    gateway.listeners = {
      inherit wild;
      own = {
        hostname = "own.k8s.example.com";
        tls = "passthrough";
      };
    };
  });
  test_clusterFreeEntryPoints = {
    expr = let
      instances = clustered {
        entryPoints = {
          git = {
            port = 22222;
            protocol = "tcp";
          };
          raw = {
            port = 9000;
            protocol = "tcp";
          };
          game = {
            port = 9000;
            protocol = "udp";
          };
        };
      };
      front =
        withEndpoints {
          ssh = {
            protocol = "tcp";
            entryPoint = "git";
            port = 2222;
          };
        }
        instances.front;
      found = builtins.head (exported "ingress" (mkEvaled (instances // {inherit front;})) "gate");
    in {
      inherit (found.sites) freeEntryPoints;
      reserved = builtins.length found.gateway.reservedPorts;
    };
    expected = {
      freeEntryPoints = {
        tcp = ["raw"];
        udp = ["game"];
      };
      reserved = 3;
    };
  };
  test_clusterListenerFromVar = {
    expr = let
      evaluated = mkEvaled (clustered {
        gateway.listeners.pasted = {
          hostname = "*.example.net";
          certificate = "var";
        };
      });
    in {
      inherit ((builtins.head (exported "ingress" evaluated "gate")).gateway.listeners.pasted) secret;
      # its key is no business of the entry machine's units
      onEntry = evaluated.config.nixosConfigurations.gate.config.clan.core.vars.generators ? "ingress-front-certificate-wildcard.example.net";
    };
    expected = {
      secret = "ingress-front-pasted";
      onEntry = false;
    };
  };
  test_clusterAnnotationOverVar = fires "makes cert-manager write the same Secret" (clustered {
    gateway = {
      annotations."cert-manager.io/cluster-issuer" = "acme";
      listeners.pasted = {
        hostname = "*.example.net";
        certificate = "var";
      };
    };
  });
  # --- who may come in
  test_sourcesSet = {
    expr = let
      inherit
        ((mkEvaled (base
          // {
            front = front {
              acme = {
                email = "admin@example.com";
                challenge = "dns";
                dnsProvider = "rfc2136";
              };
              sources = ["set:cloudflare" "198.51.100.7"];
            } ["gate"];
          })).config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-front)
        content
        ;
    in
      map (text: lib.hasInfix text content) [
        "198.51.100.7"
        "173.245.48.0/20"
        "2400:cb00::/32"
        "ip saddr @sources4 fib daddr type local"
        "ip6 saddr @sources6 fib daddr type local"
      ];
    expected = [true true true true true];
  };
  test_sourcesNone = {
    expr = lib.hasInfix "saddr" evaled.config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-front.content;
    expected = false;
  };
  test_sourcesUnknownSet = fires "does not pin" (base // {front = front {sources = ["set:nobody"];} ["gate"];} // {app = server "gate" {tls = "passthrough";};});
  test_sourcesNoAddress = fires "is no address, no network" (base // {front = front {sources = ["example.com"];} ["gate"];} // {app = server "gate" {tls = "passthrough";};});
  test_sourcesKeepTheIssuerOut = fires "`sources` keeps them out" (base // {front = front {sources = ["198.51.100.7"];} ["gate"];});
  test_clientAuthNeedsCa = fires "needs `clientAuth.ca`" (base // {front = front {clientAuth.mode = "require";} ["gate"];});
  test_clientAuthOffWithCa = fires "has no effect with" (base // {front = front {clientAuth.ca = pem;} ["gate"];});
  test_clientAuthPassthrough = fires "cannot ask for a client certificate" (base
    // {
      front = front {
        clientAuth = {
          mode = "require";
          ca = pem;
        };
      } ["gate"];
      app = server "gate" {tls = "passthrough";};
    });
  test_clientAuthListenerPassthrough = fires "'own.example.org' is passed through" (clustered {
    clientAuth = {
      mode = "require";
      ca = pem;
    };
    gateway.listeners.own = {
      hostname = "own.example.org";
      tls = "passthrough";
    };
  });
  # --- behind another instance (D215)
  test_behind = clean (behind {} {});
  test_behindRoutes = {
    expr = let
      gate = (mkEvaled (behind {} {})).config.nixosConfigurations.gate.config;
      file = instance: name: builtins.fromJSON gate.environment.etc."ingress/${instance}/${name}".source.text;
      handed = (file "front" "backend-instance-inner.yaml").tcp;
    in {
      server = handed.services.backend-instance-inner.loadBalancer.servers;
      proxy = handed.serversTransports.backend-instance-inner.proxyProtocol.version;
      rules = lib.sort builtins.lessThan (lib.mapAttrsToList (_: r: r.rule) handed.routers);
      exactFirst = let
        of = rule: (builtins.head (builtins.filter (r: lib.hasPrefix rule r.rule) (builtins.attrValues handed.routers))).priority;
      in
        of "HostSNI(" > of "HostSNIRegexp(";
      noRedirect = !lib.hasInfix "redirect to" gate.networking.nftables.tables.ingress-inner.content;
    };
    expected = {
      server = [{address = "127.0.0.1:28443";}];
      proxy = 2;
      rules = ["HostSNI(`in.example.com`)" "HostSNIRegexp(`^[^.]+\\.apps\\.example\\.com$`)"];
      exactFirst = true;
      noRedirect = true;
    };
  };
  test_behindDnsTargets = {
    expr = map (e: e.dns.targets.ipv4) (builtins.filter (e: e.instance == "inner") (exported "ingress" (mkEvaled (behind {} {})) "gate"));
    expected = [
      [
        {
          kind = "address";
          address = "192.0.2.10";
        }
      ]
    ];
  };
  test_behindNobody = fires "which is no instance on this machine" (removeAttrs (behind {} {}) ["front" "app"]);
  test_behindItself = fires "is 'inner' itself" (behind {} {behind.instance = "inner";});
  test_behindTwice = {
    expr = lib.any (lib.hasInfix "name that one") (messages (behind {
      behind.instance = "inner";
      http3.enable = false;
    } {}) "gate");
    expected = true;
  };
  test_behindHttp3 = fires "would offer HTTP/3" (behind {} {http3.enable = true;});
  test_behindSourcesAvoided = fires "lets others in" (behind {} {sources = ["198.51.100.0/24"];});
  test_behindSourcesSame = clean (behind {
    sources = ["198.51.100.0/24"];
    certificates.default = "var";
  } {sources = ["198.51.100.0/24"];});
  test_behindProxied = fires "would take the proxy for the client" (behind {
    trustedProxies = ["198.51.100.0/24"];
    crowdsec.enable = false;
  } {crowdsec.enable = false;});
  test_behindAcme = fires "the issuer's check may end at" (behind {} {certificates.default = "acme";});
  test_behindEntryPoint = fires "hands on HTTPS only" (behind {} {entryPoints.raw.port = 7000;});
  test_behindMutualFront = {
    expr = lib.any (lib.hasInfix "cannot ask for a client certificate") (messages (behind {
      clientAuth = {
        mode = "require";
        ca = pem;
      };
    } {}) "gate");
    expected = true;
  };
  test_behindNameTwice = {
    expr = let
      found = messages (behind {} {
        behind = {
          instance = "front";
          hostnames = ["app.example.com"];
        };
      }) "gate";
    in
      map (needle: lib.any (lib.hasInfix needle) found) ["is passed through by one backend and terminated for another" "two backends want app.example.com/"];
    expected = [true true];
  };
  test_behindNamesAlone = fires "is set without `behind.instance`" (base // {front = front {behind.hostnames = ["x.example.com"];} ["gate"];});
  test_trustedNeedsPlugin = fires "no ban would act" (base // {front = front {trustedProxies = ["198.51.100.0/24"];} ["gate"];});
  test_trustedWithoutCrowdsec = clean (base
    // {
      front = front {
        trustedProxies = ["198.51.100.0/24"];
        crowdsec.enable = false;
      } ["gate"];
    });
  test_trustedEverybody = fires "holds a network of everybody" (base
    // {
      front = front {
        trustedProxies = ["0.0.0.0/0"];
        crowdsec.remediation = "plugin";
      } ["gate"];
    });
  test_trustedOutsideSources = fires "it could never connect" (base
    // {
      front = front {
        sources = ["198.51.100.7"];
        trustedProxies = ["set:cloudflare"];
        crowdsec.remediation = "plugin";
      } ["gate"];
      app = server "gate" {tls = "passthrough";};
    });
  test_trustedUnknownSet = fires "no pinned `set:<name>`" (base
    // {
      front = front {
        trustedProxies = ["set:nobody"];
        crowdsec.remediation = "plugin";
      } ["gate"];
    });
  test_plugin = let
    gate =
      (mkEvaled (base
        // {
          front = front {
            trustedProxies = ["set:cloudflare"];
            crowdsec.remediation = "plugin";
          } ["gate"];
        })).config.nixosConfigurations.gate.config;
  in {
    expr = {
      problems = map (a: a.message) (builtins.filter (a: !a.assertion && lib.hasPrefix "ingress" a.message) gate.assertions);
      key = gate.clan.core.vars.generators ? ingress-crowdsec-plugin-gate-front;
      directory = lib.hasInfix "traefik-plugin-crowdsec-bouncer" (toString gate.systemd.services.ingress-front.serviceConfig.WorkingDirectory);
    };
    expected = {
      problems = [];
      key = true;
      directory = true;
    };
  };
  test_http3Off = {
    expr = lib.hasInfix "udp dport 443" (mkEvaled (base // {front = front {http3.enable = false;} ["gate"];})).config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-front.content;
    expected = false;
  };
  test_http3On = {
    expr = lib.hasInfix "udp dport 443" evaled.config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-front.content;
    expected = true;
  };
  test_clusterDnsTokenInScope = fires "a DNS token stays in the cluster" (clustered {dnsTokenSecret.namespace = "web";});
  test_statusAddress = clean (clustered {gateway.statusAddress = "front.example.com";});
  # an address would name one family only
  test_statusAddressIp4 = fires "is no hostname" (clustered {gateway.statusAddress = "203.0.113.1";});
  test_statusAddressIp6 = fires "is no hostname" (clustered {gateway.statusAddress = "2001:db8::a";});
  test_statusAddressWithoutCluster = fires "`gateway.statusAddress` is set without a `cluster`" (base // {front = front {gateway.statusAddress = "front.example.com";} ["gate"];});
  test_dnsTokenWithoutCluster = fires "`dnsTokenSecret` is set without a `cluster`" (base // {front = front {dnsTokenSecret = {};} ["gate"];});
  test_clusterHostUnderPassthrough = fires "which passes TLS through" (clustered {
    gateway.listeners.all = {
      hostname = "*.example.com";
      tls = "passthrough";
    };
  });
  test_clusterNameTwice = fires "is a listener's and a host backend's" (clustered {gateway.listeners.wild = wild // {hostname = "app.example.com";};});
  test_clusterNoSite = fires "knows no address of this machine" (removeAttrs (clustered {}) ["site"]);
  # an entry machine on a node of its cluster (hole 9)
  test_clusterNode = clean (removeAttrs (clustered {}) ["site"] // {prod = kube ["back" "gate"] true;});
  test_clusterNodePool = fires "is in a load balancer pool" (removeAttrs (clustered {addresses.ipv4 = ["198.51.100.7"];}) ["site"]
    // {
      prod =
        lib.recursiveUpdate (kube ["back" "gate"] true) {roles.server.settings.pools.public.blocks = ["198.51.100.0/28"];};
    });

  # one machine per instance (D256)
  test_twoEntries = fires "one machine serves an instance" (base // {front = front {addresses.ipv4 = ["198.51.100.7"];} ["gate" "back"];});
  test_sshSources = fires "`hostFirewall.sshSources`: 'office'" (base // {front = front {hostFirewall.sshSources = ["office"];} ["gate"];});
  test_hostFirewall = {
    expr = let
      table = settings: (mkEvaled (base // {front = front settings ["gate"];})).config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-host.content;
    in
      map (settings: map (text: lib.hasInfix text (table settings)) ["mDNS" "admins"]) [{} {hostFirewall.sshSources = ["203.0.113.7"];}];
    # no sshd here: nothing to shut
    expected = [[true false] [true false]];
  };
  test_connections = {
    expr = let
      table = settings: (mkEvaled (base // {front = front settings ["gate"];})).config.nixosConfigurations.gate.config.networking.nftables.tables.ingress-front.content;
    in
      map (lib.hasInfix "limit rate over 50/second burst 200 packets") [
        (table {})
        (table {
          limits.connections = {
            perSecond = 50;
            burst = 200;
          };
        })
      ];
    expected = [false true];
  };
  test_layer4WrongProtocol = fires "is tcp" (base
    // {
      front = front {entryPoints.db.port = 5432;} ["gate"];
      app = server "gate" {
        protocol = "udp";
        hostnames = [];
        entryPoint = "db";
      };
    });
}
