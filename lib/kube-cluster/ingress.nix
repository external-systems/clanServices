# The cluster's side of the `ingress` instances that read it
# (specs/ingress.md §6.2, §6.5, §10.2): found by their export, as the
# `floating-ip` instances are. A cluster no instance names renders
# nothing of this.
{lib}: let
  identity = import ../ingress-identity.nix;
  admission = import ./ingress-admission.nix {inherit lib;};
  anyOf = provider: lib.any (i: i.providers.${provider});
  transportOf = clanLib: exports: machine:
    lib.concatMap (value: builtins.filter (a: a != null) [(value.node_transport.ipv4 or null) (value.node_transport.ipv6 or null)])
    (builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machine) exports));
  family = v6: list: lib.unique (builtins.filter (a: lib.hasInfix ":" a == v6) list);
in rec {
  inherit identity;
  secrets = import ./ingress-secrets.nix {inherit lib;};

  # [{ name; machines; namespaces; gateway; providers; sites;
  # addresses = { v4; v6; }; }], one per instance, sorted by name.
  resolve = {
    clanLib,
    exports,
    clusterName,
  }: let
    all = lib.mapAttrsToList (key: value: {
      inherit (clanLib.parseScope key) machineName;
      ingress = value.ingress or null;
    }) (clanLib.selectExports (_: true) exports);
    mine = builtins.filter (e: e.ingress != null && (e.ingress.cluster or null) == clusterName) all;
    addressesOf = transportOf clanLib exports;
    # What a packet of the machine toward a pod may have as its sender. A
    # machine with several IPv6 addresses sends from any of them, not
    # from the one the site knows: netif's, and those of its instances.
    sendersOf = machine: let
      values = builtins.attrValues (clanLib.selectExports (scope: scope.machineName == machine) exports);
      plain = address: builtins.head (lib.splitString "/" address);
      own =
        lib.concatMap (value:
          lib.concatMap (link: link.addresses) (builtins.attrValues (value.netif.links or {}))
          ++ map (target: target.address) (value.ingress.dns.targets.ipv6 or []))
        values;
    in
      lib.unique (addressesOf machine ++ builtins.filter (a: lib.hasInfix ":" a && !lib.hasPrefix "fe80:" (lib.toLower a)) (map plain own));
  in
    lib.mapAttrsToList (name: found: let
      machines = lib.unique (map (e: e.machineName) found);
      addresses = lib.concatMap addressesOf machines;
    in {
      inherit name machines;
      # the same on every entry machine: instance settings
      inherit ((builtins.head found).ingress) scope namespaces gateway providers dnsTokenSecret clientCa;
      # what the entry machines serve themselves, on any of them
      sites = let
        of = pick: map (e: pick e.ingress.sites) found;
        common = pick: lib.foldl' lib.intersectLists (builtins.head (of pick)) (of pick);
      in {
        hostnames = lib.sort builtins.lessThan (lib.unique (lib.concatLists (of (s: s.hostnames))));
        freeEntryPoints = {
          tcp = common (s: s.freeEntryPoints.tcp);
          udp = common (s: s.freeEntryPoints.udp);
        };
      };
      addresses = {
        v4 = family false addresses;
        v6 = family true addresses;
      };
      senders = lib.genAttrs machines sendersOf;
    })
    (lib.groupBy (e: e.ingress.instance) mine);

  # Who reads the logs of proxies here (D253): [{ name; namespaces;
  # addresses = { v4; v6; }; }], one per instance, sorted by name.
  resolveLogs = {
    clanLib,
    exports,
    clusterName,
  }: let
    all = lib.mapAttrsToList (key: value: {
      inherit (clanLib.parseScope key) machineName;
      logs = value.ingress_logs or null;
    }) (clanLib.selectExports (_: true) exports);
    mine = builtins.filter (e: e.logs != null && (e.logs.cluster or null) == clusterName) all;
  in
    lib.mapAttrsToList (name: found: let
      addresses = lib.concatMap (e: transportOf clanLib exports e.machineName) found;
    in {
      inherit name;
      namespaces = lib.unique (lib.concatMap (e: e.logs.namespaces) found);
      addresses = {
        v4 = family false addresses;
        v6 = family true addresses;
      };
    })
    (lib.groupBy (e: e.logs.instance) mine);

  # Its rights: pods and their logs, in the namespaces it names. Those
  # exist, as an instance's do, and are never pruned.
  logObjects = {
    readers,
    labels,
  }: let
    rbac = "rbac.authorization.k8s.io";
    of = reader: let
      name = identity.logsUser reader.name;
    in
      map (namespace: {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = namespace;
      })
      reader.namespaces
      ++ [
        {
          apiVersion = "${rbac}/v1";
          kind = "ClusterRole";
          metadata = {inherit name labels;};
          rules = [
            {
              apiGroups = [""];
              resources = ["pods"];
              verbs = ["get" "list" "watch"];
            }
            {
              apiGroups = [""];
              resources = ["pods/log"];
              verbs = ["get"];
            }
          ];
        }
      ]
      ++ map (namespace: {
        apiVersion = "${rbac}/v1";
        kind = "RoleBinding";
        metadata = {inherit name namespace labels;};
        roleRef = {
          apiGroup = rbac;
          kind = "ClusterRole";
          inherit name;
        };
        subjects = [
          {
            apiGroup = rbac;
            kind = "User";
            inherit name;
          }
        ];
      })
      reader.namespaces;
  in
    lib.concatMap of readers;

  # One entry per machine for the pod gate: [{ machine; name; cidrs;
  # labels; }]. A machine that serves several instances reaches the pods
  # of each. `publicIPv6` (an `hcloud` site): there the machine's IPv6
  # address arrives beside the internet, which can forge it. It reaches
  # the pods on the private network by IPv4, so no label opens a pod to
  # its IPv6 addresses (D232).
  gateEntries = {
    publicIPv6 ? false,
  }: instances: let
    machines = lib.unique (lib.concatMap (i: i.machines) instances);
    cidr = address:
      if lib.hasInfix ":" address
      then "${address}/128"
      else "${address}/32";
  in
    builtins.filter (e: e.cidrs != []) (lib.concatMap (machine: let
        on = builtins.filter (i: lib.elem machine i.machines) instances;
        cidrs = lib.unique (map cidr (builtins.head on).senders.${machine});
        labels = map (i: identity.label i.name) on;
        byFamily = lib.partition (lib.hasInfix ":") cidrs;
      in
        if publicIPv6
        then [
          {
            inherit machine labels;
            name = machine;
            cidrs = byFamily.wrong;
          }
          {
            inherit machine;
            name = "${machine}-public-ipv6";
            cidrs = byFamily.right;
            labels = null;
          }
        ]
        else [
          {
            inherit machine cidrs labels;
            name = machine;
          }
        ])
      machines);

  # The pod gate (D193): a pod takes an entry machine when it, or its
  # namespace, carries the label of an instance that machine serves (or
  # the one for everybody outside). `clan-outside-to-pods` leaves these
  # addresses out, and each machine has a deny of its own instead.
  gatePolicies = {
    manifestLabels,
    outsideLabel,
    entries,
  }:
    map (entry: {
      name = "clan-ingress-${entry.name}";
      metadata.labels = manifestLabels;
      spec = {
        description =
          if entry.labels == null
          then "No pod takes the entry machine ${entry.machine} on its public IPv6 addresses: it reaches pods on the private network."
          else "No pod takes the entry machine ${entry.machine} unless it, or its namespace, is labelled for an ingress instance of that machine.";
        endpointSelector.matchExpressions =
          lib.optionals (entry.labels != null) (lib.concatMap (label: [
              {
                inherit (label) key;
                operator = "NotIn";
                values = [label.value];
              }
              {
                key = "io.cilium.k8s.namespace.labels.${label.key}";
                operator = "NotIn";
                values = [label.value];
              }
            ]) ([outsideLabel]
              ++ map (key: {
                inherit key;
                value = "allow";
              })
              entry.labels));
        enableDefaultDeny = {
          ingress = false;
          egress = false;
        };
        ingressDeny = [{fromCIDR = entry.cidrs;}];
      };
    })
    entries;

  # Upstream's CRDs, applied as they are: not parsed in Nix, and without
  # the cluster's label. The writer prunes what carries it, and a pruned
  # CRD would take every route with it.
  manifests = orgLib: instances:
    [orgLib.gateway-api.manifest]
    ++ lib.optional (anyOf "crd" instances) orgLib.traefik-crds.manifest;

  # GatewayClass and Gateway are custom resources although their group
  # ends in `k8s.io`.
  crdOfKind = {
    Gateway = "gateways.gateway.networking.k8s.io";
    GatewayClass = "gatewayclasses.gateway.networking.k8s.io";
  };

  # The objects of every instance, in apply order.
  objects = {
    instances,
    labels,
  }: let
    rbac = "rbac.authorization.k8s.io";
    api = "gateway.networking.k8s.io";
    watch = ["list" "watch"];
    of = instance: let
      name = "clan-${identity.class instance.name}";
      class = identity.class instance.name;
      subjects = [
        {
          apiGroup = rbac;
          kind = "User";
          name = identity.user instance.name;
        }
      ];
      role = roleName: rules: {
        apiVersion = "${rbac}/v1";
        kind = "ClusterRole";
        metadata = {
          name = roleName;
          inherit labels;
        };
        inherit rules;
      };
      roleRef = roleName: {
        apiGroup = rbac;
        kind = "ClusterRole";
        name = roleName;
      };
      tlsListener = _: listener: {
        port = listener.ownPort;
        inherit (listener) hostname;
        allowedRoutes.namespaces = fromScope;
        protocol =
          if listener.tls == "passthrough"
          then "TLS"
          else "HTTPS";
        tls =
          if listener.tls == "passthrough"
          then {mode = "Passthrough";}
          else {
            mode = "Terminate";
            certificateRefs = [
              {
                kind = "Secret";
                name = listener.secret;
              }
            ];
          };
      };
      fromScope = {
        from = "Selector";
        selector.matchLabels.${identity.label instance.name} = "allow";
      };
      inherit (instance) providers;
      wholeCluster = instance.scope == "cluster";
      core = resources: {
        apiGroups = [""];
        inherit resources;
        verbs = watch;
      };
      # everything it reads beside Secrets, and the status it writes
      reads =
        [
          (core ["services" "configmaps"])
          {
            apiGroups = ["discovery.k8s.io"];
            resources = ["endpointslices"];
            verbs = watch;
          }
          {
            apiGroups = [api];
            resources = gatewayKinds ++ ["referencegrants"];
            verbs = watch;
          }
          {
            apiGroups = [api];
            resources = map (kind: "${kind}/status") gatewayKinds;
            verbs = ["update"];
          }
        ]
        ++ lib.optional providers.crd {
          apiGroups = ["traefik.io"];
          resources = traefikKinds;
          verbs = watch;
        }
        ++ lib.optionals providers.ingress [
          {
            apiGroups = ["networking.k8s.io"];
            resources = ["ingresses"];
            verbs = watch;
          }
          {
            apiGroups = ["networking.k8s.io"];
            resources = ["ingresses/status"];
            verbs = ["update"];
          }
        ];
      classes = lib.optionals providers.ingress [
        {
          apiGroups = ["networking.k8s.io"];
          resources = ["ingressclasses"];
          verbs = watch;
        }
        # Traefik looks up IngressClasses and Nodes together or not at all
        {
          apiGroups = [""];
          resources = ["nodes"];
          verbs = watch;
        }
      ];
    in
      # No cluster label on a namespace either: pruned, it would take
      # everything in it.
      map (namespace: {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {
          name = namespace;
          labels.${identity.label instance.name} = "allow";
        };
      })
      instance.namespaces
      ++ [
        (role name (classes
          ++ lib.optionals wholeCluster reads
          ++ [
            {
              apiGroups = [""];
              resources = ["namespaces"];
              verbs = watch;
            }
            {
              apiGroups = [api];
              resources = ["gatewayclasses"];
              verbs = watch;
            }
            {
              apiGroups = [api];
              resources = ["gatewayclasses/status"];
              resourceNames = [class];
              verbs = ["update"];
            }
          ]))
        {
          apiVersion = "${rbac}/v1";
          kind = "ClusterRoleBinding";
          metadata = {inherit name labels;};
          roleRef = roleRef name;
          inherit subjects;
        }
        # Bound in the instance's namespaces only: Secrets always, with
        # the scope `namespaces` everything.
        (role "${name}-namespace" ([(core ["secrets"])] ++ lib.optionals (!wholeCluster) reads))
      ]
      ++ map (namespace: {
        apiVersion = "${rbac}/v1";
        kind = "RoleBinding";
        metadata = {
          inherit name namespace labels;
        };
        roleRef = roleRef "${name}-namespace";
        inherit subjects;
      })
      instance.namespaces
      ++ [
        {
          apiVersion = "${api}/v1";
          kind = "GatewayClass";
          metadata = {
            name = class;
            inherit labels;
          };
          spec.controllerName = "traefik.io/gateway-controller";
        }
      ]
      ++ lib.optional providers.ingress {
        apiVersion = "networking.k8s.io/v1";
        kind = "IngressClass";
        metadata = {
          name = class;
          inherit labels;
        };
        spec.controller = "traefik.io/ingress-controller";
      }
      ++ admission.objects {inherit instance labels;}
      # In each namespace: a Gateway of its own names it there.
      ++ lib.optionals (instance.clientCa != "") (map (namespace: {
          apiVersion = "v1";
          kind = "ConfigMap";
          metadata = {
            name = identity.clientCa instance.name;
            inherit namespace labels;
          };
          data."ca.crt" = instance.clientCa;
        })
        instance.namespaces)
      ++ lib.optional instance.gateway.enable {
        apiVersion = "${api}/v1";
        kind = "Gateway";
        metadata =
          {
            name = class;
            inherit (instance.gateway) namespace;
            inherit labels;
          }
          // lib.optionalAttrs (instance.gateway.annotations != {}) {inherit (instance.gateway) annotations;};
        spec =
          # Traefik's default TLS options do not reach a Gateway (§6.4)
          lib.optionalAttrs (instance.clientCa != "") {
            tls.frontend.default.validation.caCertificateRefs = [
              {
                group = "";
                kind = "ConfigMap";
                name = identity.clientCa instance.name;
              }
            ];
          }
          // {
            gatewayClassName = class;
          }
          # New domains from GitOps: a ListenerSet of a namespace that
          # carries the label (D221)
          // lib.optionalAttrs wholeCluster {allowedListeners.namespaces = fromScope;}
          // {
            # A listener names the instance's own port: Traefik finds the
            # entry point by it, and nftables maps the public one to it.
            listeners =
              [
                {
                  name = "http";
                  port = instance.gateway.httpPort;
                  protocol = "HTTP";
                  allowedRoutes.namespaces = fromScope;
                }
              ]
              ++ lib.mapAttrsToList (listenerName: listener: tlsListener listenerName listener // {name = listenerName;}) instance.gateway.listeners;
          };
      };
    traefikKinds = ["ingressroutes" "ingressroutetcps" "ingressrouteudps" "middlewares" "middlewaretcps" "serverstransports" "serverstransporttcps" "tlsoptions" "tlsstores" "traefikservices"];
    gatewayKinds = ["gateways" "httproutes" "grpcroutes" "tcproutes" "tlsroutes" "backendtlspolicies" "listenersets"];
  in
    lib.concatMap of instances;

  # The static token file of the API servers, made at boot from the vars:
  # `token,user,uid,"group"` per user. The API server reads it at its
  # start only, so a new token needs a restart of each.
  tokenFile = distroName: "/run/clan-${distroName}-tokens/ingress.csv";
  mkTokenUnit = {
    pkgs,
    distroName,
    serverUnit,
    # [{ user; group; path; }], the path of its token
    users,
  }: {
    systemd.services."${distroName}-ingress-tokens" = {
      description = "The API server's token file: the ingress instances and the log readers";
      requiredBy = [serverUnit];
      before = [serverUnit];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      path = [pkgs.coreutils];
      script = ''
        set -euo pipefail
        install -d -m 0700 ${dirOf (tokenFile distroName)}
        {
          ${lib.concatMapStringsSep "\n  " (u: ''
            printf '%s,%s,%s,"%s"\n' "$(cat ${u.path})" ${u.user} ${u.user} ${u.group}'')
          users}
        } > ${tokenFile distroName}.new
        mv ${tokenFile distroName}.new ${tokenFile distroName}
      '';
    };
  };
}
