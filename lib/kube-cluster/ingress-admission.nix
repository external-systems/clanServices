# What an object in an `ingress` instance's namespaces may ask of the
# instance (specs/ingress.md §6.6, D198, D213). Traefik itself lets a
# route take any hostname at any priority, and name services and
# certificate resolvers of the entry machine. So per instance and kind:
# one admission policy, bound to the namespaces labelled for it.
#
# An instance with the scope `cluster` reads the objects of every
# namespace, labelled or not. So there every policy is bound to all of
# them, and an object of the instance's class outside a labelled
# namespace is refused (D221).
#
# The hostnames are the entry machine's own sites. Their routers also
# outrank every priority allowed here, so a route written before the
# policy, or a pattern that matches such a name, wins nothing either.
{lib}: let
  identity = import ../ingress-identity.nix;
  text = value: "'${value}'";
  celList = values: "[${lib.concatMapStringsSep ", " text values}]";
  # `a.b` when present, else `other`; every step may be missing
  path = root: steps: other: let
    prefixes = lib.genList (n: lib.concatStringsSep "." ([root] ++ lib.take (n + 1) steps)) (builtins.length steps);
  in "(${lib.concatMapStringsSep " && " (p: "has(${p})") prefixes} ? ${lib.last prefixes} : ${other})";
  list = steps: path "object.spec" steps "[]";
  must = expression: message: {inherit expression message;};
  own = names: "!(${names}.exists(s, s.name.contains('@')))";
  foreignService = "A route leads to Services of the cluster only: a service name with '@' is Traefik's own or the entry machine's.";
  annotations = "(has(object.metadata.annotations) ? object.metadata.annotations : {})";
  noResolver = must "${path "object.spec" ["tls" "certResolver"] "''"} == ''" "Certificates come from a Secret: `tls.certResolver` would order them with the entry machine's account.";
in rec {
  # Host sites' routers start above this (services/ingress/traefik.nix).
  inherit (identity) hostPriority;

  # {resource -> {group; version; when; rules;}} of one instance.
  policies = instance: let
    inherit (instance) gateway providers sites;
    class = identity.class instance.name;
    wholeCluster = instance.scope == "cluster";
    label = identity.label instance.name;
    joined = lib.optional wholeCluster (must "has(namespaceObject.metadata.labels) && ${text label} in namespaceObject.metadata.labels && namespaceObject.metadata.labels[${text label}] == 'allow'" "This namespace has not joined the instance: it needs the label ${label}=allow.");
    # the routes that could be the instance's: those of its Gateway, or
    # of a ListenerSet
    ofGateway =
      if wholeCluster && gateway.enable
      then "${list ["parentRefs"]}.exists(p, p.name == ${text class} || (has(p.kind) && p.kind == 'ListenerSet'))"
      else null;
    # what a listener written in the cluster may not take
    listenerRules =
      [
        (must "object.spec.listeners.all(l, !has(l.hostname) || ${free "l.hostname"})" taken)
        (must "object.spec.listeners.all(l, l.protocol != 'TLS' || (has(l.hostname) && ${celList exact}.all(n, !l.hostname.startsWith('*.') || !n.endsWith(l.hostname.substring(1)))))" "A TLS listener needs a hostname that covers no site of the entry machine.")
        (must "object.spec.listeners.all(l, !(l.protocol in ['TCP', 'UDP']) || !(l.port in [${lib.concatMapStringsSep ", " toString gateway.reservedPorts}]))" "This port is the entry machine's own.")
      ]
      ++ lib.optional wholeCluster (must "object.spec.listeners.all(l, !has(l.allowedRoutes) || !has(l.allowedRoutes.namespaces) || !has(l.allowedRoutes.namespaces.from) || l.allowedRoutes.namespaces.from in ['Same', 'None'] || (l.allowedRoutes.namespaces.from == 'Selector' && has(l.allowedRoutes.namespaces.selector) && has(l.allowedRoutes.namespaces.selector.matchLabels) && ${text label} in l.allowedRoutes.namespaces.selector.matchLabels && l.allowedRoutes.namespaces.selector.matchLabels[${text label}] == 'allow'))" "Routes come from this namespace or from those with the label ${label}=allow: `allowedRoutes.namespaces.from` is Same, or Selector with that label in `matchLabels`.");
    noTls = whenMutual [(must "object.spec.listeners.all(l, l.protocol != 'TLS')" "${certain}: a TLS listener cannot.")];
    wild = map (lib.removePrefix "*") (builtins.filter (lib.hasPrefix "*.") sites.hostnames);
    exact = builtins.filter (n: !lib.hasPrefix "*." n) sites.hostnames;
    free = name: "(!(${name} in ${celList exact}) && !(${celList wild}.exists(s, ${name}.endsWith(s))))";
    taken = "This hostname is a site of the entry machine.";
    low = "Priorities from ${toString hostPriority} on are the entry machine's own sites'.";
    ofClass = "${path "object.spec" ["ingressClassName"] "('kubernetes.io/ingress.class' in ${annotations} ? ${annotations}['kubernetes.io/ingress.class'] : '')"} == ${text class}";
    routes = list ["routes"];
    services = "${routes}.all(r, !has(r.services) || ${own "r.services"})";
    entryPoints = allowed: "${list ["entryPoints"]}.all(e, e in ${celList allowed})";
    hostnames = {
      group = "gateway.networking.k8s.io";
      version = "*";
      when = ofGateway;
      rules = [(must "${list ["hostnames"]}.all(h, ${free "h"})" taken)];
    };
    traefik = when: rules: {
      group = "traefik.io";
      version = "v1alpha1";
      inherit when rules;
    };
    # Mutual TLS: what would let a client in without its certificate
    mutual = instance.clientCa != "";
    whenMutual = lib.optionals mutual;
    certain = "This instance asks every client for a certificate (`clientAuth`)";
    noOptions = must "${path "object.spec" ["tls" "options" "name"] "''"} == ''" "${certain}: `tls.options` would replace that.";
    validation = "object.spec.tls.frontend.default.validation";
    asks = "has(object.spec.tls) && has(object.spec.tls.frontend) && has(object.spec.tls.frontend.default) && has(${validation})";
    gatewayAsks = whenMutual [
      (must "${asks} && size(${validation}.caCertificateRefs) == 1 && ${validation}.caCertificateRefs.all(r, r.kind == 'ConfigMap' && r.name == ${text (identity.clientCa instance.name)} && (!has(r.namespace) || r.namespace == object.metadata.namespace)) && (!has(${validation}.mode) || ${validation}.mode == 'AllowValidOnly') && size(${path "object.spec" ["tls" "frontend" "perPort"] "[]"}) == 0" "${certain}: `spec.tls.frontend.default.validation` names the ConfigMap `${identity.clientCa instance.name}` and nothing else, without `perPort`.")
    ];
    # `match` as Traefik reads it: one exact name in backticks
    sni = "'^HostSNI\\\\(`[a-z0-9]([a-z0-9.-]*[a-z0-9])?`\\\\)$'";
  in
    {
      httproutes = hostnames;
      grpcroutes = hostnames;
      tlsroutes = hostnames;
      gateways = {
        group = "gateway.networking.k8s.io";
        version = "*";
        when = "object.spec.gatewayClassName == ${text class}";
        rules =
          joined
          ++ gatewayAsks
          ++ noTls
          ++ (
            if gateway.enable
            then [(must "object.metadata.name == ${text class} && object.metadata.namespace == ${text gateway.namespace}" "The instance has one Gateway, `${gateway.namespace}/${class}`, and its listeners are in the inventory.")]
            else listenerRules
          );
      };
      # New domains from GitOps. Its listeners take the client check of
      # their Gateway.
      listenersets = {
        group = "gateway.networking.k8s.io";
        version = "*";
        when =
          if gateway.enable
          then "object.spec.parentRef.name == ${text class}"
          else null;
        rules =
          joined
          ++ noTls
          ++ listenerRules
          ++ [
            (must "object.spec.listeners.all(l, !(l.protocol in ['HTTPS', 'TLS']) || l.port == ${toString gateway.httpsPort})" "A listener names the instance's own port: ${toString gateway.httpsPort}, behind the public 443.")
            (must "object.spec.listeners.all(l, l.protocol != 'HTTP' || l.port == ${toString gateway.httpPort})" "A listener names the instance's own port: ${toString gateway.httpPort}, behind the public 80.")
          ];
      };
    }
    # Who may write in the namespace could otherwise bring a CA of their
    # own. The bundle writes the same text, so it passes.
    // lib.optionalAttrs mutual {
      configmaps = {
        group = "";
        version = "v1";
        when = "object.metadata.name == ${text (identity.clientCa instance.name)}";
        rules = [(must "has(object.data) && object.data == {'ca.crt': ${builtins.toJSON instance.clientCa}}" "The CA of the clients is in the inventory (`clientAuth.ca`).")];
      };
    }
    // lib.optionalAttrs providers.crd {
      ingressroutes = traefik ofClass (joined
        ++ [
          (must "${routes}.all(r, !has(r.priority) || r.priority < ${toString hostPriority})" low)
          # Traefik also reads a double-quoted string, with escapes
          (must "${routes}.all(r, !r.match.contains('\"'))" "Write names and patterns in a rule in backticks.")
          (must "${routes}.all(r, ${celList sites.hostnames}.all(n, !r.match.lowerAscii().contains('`' + n + '`')))" taken)
          (must services foreignService)
          (must (entryPoints ["web" "websecure"]) "An IngressRoute is for the entry points web and websecure.")
          noResolver
        ]
        ++ whenMutual [noOptions]);
      ingressroutetcps = traefik ofClass (joined
        ++ [
          (must (entryPoints (["websecure"] ++ sites.freeEntryPoints.tcp)) "An IngressRouteTCP is for websecure and for the TCP entry points no host service uses.")
          # On 443 a TCP route comes before every HTTPS site.
          (must "(size(${list ["entryPoints"]}) > 0 && !('websecure' in ${list ["entryPoints"]})) || ${routes}.all(r, r.match.matches(${sni}))" "On websecure an IngressRouteTCP names one hostname: HostSNI(`name`), in lower case.")
          (must "${routes}.all(r, ${celList exact}.all(n, !r.match.lowerAscii().contains('`' + n + '`')) && ${celList wild}.all(s, !r.match.lowerAscii().contains(s + '`')))" taken)
          (must services foreignService)
          noResolver
        ]
        ++ whenMutual [
          (must "(size(${list ["entryPoints"]}) > 0 && !('websecure' in ${list ["entryPoints"]})) || (!${path "object.spec" ["tls" "passthrough"] "false"} && ${path "object.spec" ["tls" "options" "name"] "''"} == '')" "${certain}: on websecure no `tls.passthrough` and no `tls.options`.")
        ]);
      ingressrouteudps = traefik ofClass (joined
        ++ [
          (must "size(${list ["entryPoints"]}) > 0 && ${entryPoints sites.freeEntryPoints.udp}" "An IngressRouteUDP names its entry points, and only those no host service uses.")
          (must services foreignService)
        ]);
      traefikservices = traefik null [
        (must (lib.concatStringsSep " && " [
            (own (list ["weighted" "services"]))
            (own (list ["highestRandomWeight" "services"]))
            (own (list ["mirroring" "mirrors"]))
            "!${path "object.spec" ["mirroring" "name"] "''"}.contains('@')"
            "!${path "object.spec" ["failover" "service" "name"] "''"}.contains('@')"
            "!${path "object.spec" ["failover" "fallback" "name"] "''"}.contains('@')"
          ])
          foreignService)
      ];
      middlewares = traefik null [(must "!${path "object.spec" ["errors" "service" "name"] "''"}.contains('@')" foreignService)];
      tlsoptions = traefik null [(must "object.metadata.name != 'default'" "The instance's default TLS options are the entry machine's: name this one, and name it in the route.")];
      tlsstores = traefik null [(must "object.metadata.name != 'default'" "The instance's default certificates are the entry machine's.")];
    }
    // lib.optionalAttrs providers.ingress {
      ingresses = {
        group = "networking.k8s.io";
        version = "v1";
        when = ofClass;
        rules =
          [
            (must "!('traefik.ingress.kubernetes.io/router.priority' in ${annotations}) || int(${annotations}['traefik.ingress.kubernetes.io/router.priority']) < ${toString hostPriority}" low)
            (must "${list ["rules"]}.all(r, !has(r.host) || ${free "r.host"})" taken)
            (must "!('traefik.ingress.kubernetes.io/router.tls.certresolver' in ${annotations})" "Certificates come from a Secret: a certificate resolver is the entry machine's account.")
          ]
          ++ whenMutual [
            (must "!('traefik.ingress.kubernetes.io/router.tls.options' in ${annotations})" "${certain}: other TLS options would replace that.")
          ];
      };
    };

  # Names that mean something to other controllers of the cluster too, and
  # that Traefik takes from no namespace (`defaultTLSResourcesNamespace`).
  labelledOnly = ["tlsoptions" "tlsstores" "configmaps"];

  objects = {
    instance,
    labels,
  }:
    lib.concatLists (lib.mapAttrsToList (resource: policy: let
      name = "clan-${identity.class instance.name}-${resource}";
    in [
      {
        apiVersion = "admissionregistration.k8s.io/v1";
        kind = "ValidatingAdmissionPolicy";
        metadata = {inherit name labels;};
        spec =
          {
            failurePolicy = "Fail";
            matchConstraints.resourceRules = [
              {
                apiGroups = [policy.group];
                apiVersions = [policy.version];
                operations = ["CREATE" "UPDATE"];
                resources = [resource];
              }
            ];
            validations = policy.rules;
          }
          // lib.optionalAttrs (policy.when != null) {
            matchConditions = [
              {
                name = "of-this-instance";
                expression = policy.when;
              }
            ];
          };
      }
      {
        apiVersion = "admissionregistration.k8s.io/v1";
        kind = "ValidatingAdmissionPolicyBinding";
        metadata = {inherit name labels;};
        spec =
          {
            policyName = name;
            validationActions = ["Deny"];
          }
          // lib.optionalAttrs (instance.scope != "cluster" || lib.elem resource labelledOnly) {
            matchResources.namespaceSelector.matchLabels.${identity.label instance.name} = "allow";
          };
      }
    ]) (policies instance));
}
