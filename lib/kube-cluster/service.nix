# The ONE implementation of the k3s and rke2 clan services (hard rule 4,
# K13). `services/k3s` and `services/rke2` call this with a distro
# record that holds only what differs between the two distros:
#
#   name            "k3s" | "rke2": unit, path, var and message prefix
#   displayName     "k3s" | "RKE2": manifest and role descriptions
#   readme          the service's README.md
#   supervisor      true: the distro has a separate supervisor port
#                   (9345) behind its own HAProxy front; joins use it
#   serverUnit      the systemd unit of a server
#   agentUnit       the systemd unit of an agent
#   extraOptions    lib -> the distro's own options of the role
#                   interface (rke2: `profile`)
#   clusterInitKey  true: the distro reads `cluster-init` in its
#                   config.yaml (k3s; rke2 logs "Unknown flag")
#   imagesPackage   {package, arch} -> the distro's airgap image tarball
#   disabledAddons  the distro's packaged add-ons, all disabled (DP-K15)
#   serverConfig    {settings, resolvedCidrs} -> the distro's own keys
#                   of a server's config.yaml
#   agentConfig     {settings} -> the distro's own keys of an agent's
#   pkiGeneratorOn  "server" | "init": the machines with the PKI var
#   nixos           ctx -> the distro's runtime config (services.<name>,
#                   the config.yaml in /etc, tmpfiles)
#   pki             ctx -> how the custom CA tree reaches the distro
{
  inputs,
  distro,
}: {
  clanLib,
  lib,
  directory,
  ...
}: let
  kube = import ./. {inherit lib;};
  # `flag = "value"` with the flags of an allowlist only.
  flagSet = option: allowed:
    lib.types.addCheck (lib.types.attrsOf lib.types.str) (
      value:
        !builtins.isAttrs value
        || (let
          refused = lib.filter (flag: !lib.elem flag allowed) (builtins.attrNames value);
        in
          refused == [] || throw "${name}: ${option} does not take ${lib.concatStringsSep ", " refused}. Allowed flags (lib/kube-cluster/flags.nix): ${lib.concatStringsSep ", " allowed}")
    );
  modeScope = import ../mode-scope.nix {inherit lib;};
  inherit (distro) name;
  dataDir = "/var/lib/rancher/${name}";
  kubeconfigPath = "/etc/rancher/${name}/${name}.yaml";
  # The apiserver's own port; the LB fronts it on haproxyKubeapiPort.
  kubeapiPort = 6443;
  # The rke2 supervisor's own port (joins), when the distro has one.
  supervisorPort = 9345;

  # Resolve the per-machine node_transport export from the configured
  # transport instance (D58: the ONLY transport view the distro consumes
  # — generic schemaVersion 1, never provider service names). Returns
  # the whole export scope value, or null.
  transportExportFor = {
    exports,
    fabric,
    machineName,
  }: let
    matches = lib.attrValues (
      clanLib.selectExports (
        # inventory instance names are unique across services
        scope: scope.instanceName == fabric && scope.machineName == machineName
      )
      exports
    );
    # a machine may hold two roles of its transport (a site's `node`
    # and `gateway`): one of them exports the transport
    withTransport = builtins.filter (value: (value.node_transport or null) != null) matches;
  in
    if withTransport == []
    then null
    else builtins.head withTransport;

  # Reduce a machine's node_transport export to the validated generic
  # profile. No provider-specific export is consulted (D58).
  memberTransport = {
    instanceName,
    machineName,
    exportValue,
    expect,
  }:
    if exportValue == null
    then null
    else
      kube.transport.resolve {
        inherit instanceName machineName expect;
        transport = exportValue.node_transport or null;
      };

  # Artifact-flake Cilium facts: the releases org-pkgs ships (chart
  # version -> committed manifest, pinned image triples, airgap tarball
  # packages). Pure: committed source files.
  ciliumVersions = import (inputs.org-pkgs + "/pkgs/cilium/versions.nix");
  ciliumLib = inputs.org-pkgs.lib.cilium;
  # The static Cilium profile (D95): the values the committed manifests
  # are rendered from. The datapath check and the kernel assertions read
  # it; bundle.nix validateBundle reads the rendered ConfigMap.
  ciliumFabricStatic = import (inputs.org-pkgs + "/pkgs/cilium/values.nix");

  # Artifact-flake CoreDNS pin (D46): the uniform clan-rendered
  # cluster.local DNS image. Pure: committed source file.
  corednsVersions = import (inputs.org-pkgs + "/pkgs/coredns/versions.nix");
  coreDNSImageRef = inputs.org-pkgs.lib.coredns.imageRef;

  # Shared role interface: both server and agent consume the same cluster/node
  # options plus the distro's escape hatches.
  roleInterface = {lib, ...}: {
    imports = [
      kube.interfaces.cluster
      kube.interfaces.node
      # The Cilium release: an enum of what org-pkgs ships, so it lives
      # here (the shared interface files do not see the inputs).
      {
        options.cilium.version = lib.mkOption {
          type = lib.types.enum ciliumLib.versions;
          inherit (ciliumLib) default;
          defaultText = lib.literalMD "the org-pkgs default release (`lib.cilium.default`)";
          description = ''
            The Cilium release of the cluster, one of the releases org-pkgs
            ships. Cluster-wide: set it on the instance, not per machine.
            An upgrade is staged by changing it and deploying machine by
            machine; every node preloads its release's images, and the
            clusterInit server applies its release's manifest.
          '';
        };
      }
    ];

    # No free-form distro config (DP-K12): there is no `configOverrides`.
    # The two argument lists an operator needs take allowlisted flags
    # only, so no option can switch a guard off as a side effect.
    options =
      distro.extraOptions lib
      // {
        kubelet.args = lib.mkOption {
          type = flagSet "kubelet.args" kube.flags.kubelet;
          default = {};
          example = {
            max-pods = "250";
            system-reserved = "cpu=500m,memory=1Gi";
          };
          description = ''
            Kubelet flags of this machine, as `flag = "value"`. Only the
            flags of `lib/kube-cluster/flags.nix` are accepted: sizing,
            reservation, eviction, image garbage collection, log rotation
            and resource managers. A flag that touches authentication,
            ports, the node's identity, the cloud provider or the node's
            shutdown is refused: the service owns those.
          '';
        };
        elastic = {
          drainTimeout = lib.mkOption {
            type = lib.types.ints.between 1 600;
            default = 600;
            description = ''
              Role `elastic`: how many seconds a worker that shuts down may
              take to move its pods away. It ends as soon as they are gone.
              A provider that cuts the power sooner wins.
            '';
          };
          nodeTimeout = lib.mkOption {
            type = lib.types.ints.positive;
            default = 600;
            description = ''
              On the servers: a Node of an elastic worker that was not
              ready for this many seconds is deleted. A worker that comes
              back later has to be made anew.
            '';
          };
        };
        apiServer.args = lib.mkOption {
          type = flagSet "apiServer.args" kube.flags.apiServer;
          default = {};
          example = {
            oidc-issuer-url = "https://id.example.com";
            oidc-client-id = "kubernetes";
          };
          description = ''
            API server flags, as `flag = "value"`, added after the
            service's own. Only the flags of `lib/kube-cluster/flags.nix`
            are accepted: OIDC sign-in, request limits and tolerations.
            Admission, audit, authorization and the Service ranges belong
            to the service. Cluster-level: every server must agree.
          '';
        };
        # One distro package: `packages.k3s` on k3s, `packages.rke2` on rke2
        packages.${name} = lib.mkOption {
          # a derivation; `anything` with a check, since a role
          # interface must be JSON-serialisable (clan services)
          type = lib.types.nullOr (lib.types.addCheck lib.types.anything lib.isDerivation);
          default = null;
          defaultText = lib.literalExpression "pkgs.${name}_<org-pkgs lib.versions.defaultMinor>";
          description = ''
            The ${distro.displayName} package: the runtime and the source
            of its airgap images. null takes the newest Kubernetes minor
            every pinned component supports (org-pkgs
            `lib.versions.defaultMinor`, 1.36 with Cilium 1.20). A minor
            outside `lib.versions.supportedMinors` is refused (D34). Set it
            on the instance, so every member runs one version.
          '';
        };
      };
  };

  perInstanceFn = {
    instanceName,
    settings,
    machine,
    roles,
    exports,
    mkExports,
    meta,
    ...
  }: let
    # The members the inventory names. An elastic worker is none of them:
    # its machine here is an image, and nobody may count on it
    # (specs/tailnet-services.md §9).
    allMembers = (roles.server.machines or {}) // (roles.agent.machines or {});
    elasticMembers = roles.elastic.machines or {};
    elastic = import ../elastic {};

    roleMembers =
      (lib.mapAttrsToList (name: m: {
        machineName = name;
        role = "server";
        inherit (m) settings;
      }) (roles.server.machines or {}))
      ++ (lib.mapAttrsToList (name: m: {
        machineName = name;
        role = "agent";
        inherit (m) settings;
      }) (roles.agent.machines or {}));

    members = map (m: m.machineName) roleMembers;
    serverMembers = lib.filter (m: m.role == "server") roleMembers;
    # the static values of the profile this cluster runs
    ciliumStatic =
      if onSite
      then ciliumLib.profiles.native.values
      else ciliumFabricStatic;

    # The cluster's transport: a site (specs/site.md) or a fabric,
    # exactly one (asserted). Both give `node_transport`; the instance's
    # name is the only thing read of either (D58).
    # The tailnet is a site of its own kind (specs/tailnet-services.md
    # §5): the native profile, and no address at evaluation.
    onTailnet = settings.network.tailnet != null;
    onSite = settings.network.site != null || onTailnet;
    tailnetTags = kube.tailnet.tags instanceName;
    transportInstance =
      if onTailnet
      then settings.network.tailnet
      else if onSite
      then settings.network.site
      else settings.network.fabric;

    # D76: every member's node addresses, links and MTU come from the
    # transport (manual addresses are gone).
    allTransportExports = lib.genAttrs members (
      name:
        transportExportFor {
          inherit exports;
          fabric = transportInstance;
          machineName = name;
        }
    );

    # Per-machine resolved transport facts (null = the member has no
    # export from network.fabric; mkClusterAssertions names it).
    # On the tailnet the headscale client's export names the link and its
    # MTU.
    # An elastic worker's image has the link of any other.
    tailnetFacts = lib.genAttrs (members ++ builtins.attrNames elasticMembers) (
      machineName: let
        clients = builtins.filter (network: network != null) (
          map (value: value.private_network or null) (
            lib.attrValues (clanLib.selectExports (scope: scope.instanceName == transportInstance && scope.machineName == machineName) exports)
          )
        );
      in
        if clients == []
        then null
        else
          kube.transport.tailnet {
            link = (builtins.head clients).interface;
            inherit (builtins.head clients) mtu;
            insideRanges = lib.attrValues kube.tailnet.ranges;
          }
    );
    allTransportFacts =
      if onTailnet
      then tailnetFacts
      else
        lib.mapAttrs (
          name: exportValue:
            memberTransport {
              inherit instanceName;
              machineName = name;
              inherit exportValue;
              expect =
                if onSite
                then "site"
                else "fabric";
            }
        )
        allTransportExports;

    # SPEC.md D71: the default-route link and a router's WAN of every
    # member, from the netif and router exports (lib/kube-cluster/devices.nix).
    # An elastic worker's uplink may have a name no member's has.
    extraDevices = kube.devices.extra {
      inherit clanLib exports;
      members = members ++ builtins.attrNames elasticMembers;
    };
    # the uplinks of the members that are edge borders (entry kind `ecmp`)
    edgeUplinks = kube.devices.edgeUplinks {
      inherit clanLib exports members;
    };

    # D79: the networks the cluster's fabric carries for a service on
    # one of its machines (`fabric_origin`, D77: a router's zones with
    # `fabric = true`). They are meant to reach the cluster, so they are
    # default allowed sources of a Service front; the backends still need
    # `clan.lol/outside=allow` (H21). Read from the inventory, never typed
    # twice. Only machines on this cluster's fabric count.
    onFabric = name:
      transportExportFor {
        inherit exports;
        fabric = transportInstance;
        machineName = name;
      }
      != null;
    # DP-F21: the `client` and `admin` leaves of the cluster's fabric, by
    # their exact fabric addresses: a Service may name them. A `member`
    # leaf is no source class.
    leafSources = lib.unique (
      lib.concatMap (
        value: let
          facts = value.node_transport or {};
        in
          lib.optionals (lib.elem (facts.access or "member") ["client" "admin"]) (
            lib.optional ((facts.ipv4 or null) != null) "${facts.ipv4}/32" ++ lib.optional ((facts.ipv6 or null) != null) "${facts.ipv6}/128"
          )
      ) (lib.attrValues (clanLib.selectExports (scope: onFabric scope.machineName) exports))
    );
    # DP-K1, DP-F21 (owner 2026-12-05, "admin reaches all"): the `admin`
    # leaves of the fabric, by their exact fabric addresses, both
    # families. The pod guard admits them to every pod, and only they
    # pass the destination guard to the Service CIDRs, which runs ahead
    # of Cilium on every link of every node (so a ClusterIP whose
    # backend is on another node, where Cilium hides the sender behind
    # the entry node, is judged on the sender). A member of this
    # cluster is a node, not an admin leaf.
    adminSources = lib.unique (
      lib.concatMap (
        value: let
          facts = value.node_transport or {};
        in
          lib.optionals ((facts.access or "member") == "admin") (
            lib.optional ((facts.ipv4 or null) != null) "${facts.ipv4}/32" ++ lib.optional ((facts.ipv6 or null) != null) "${facts.ipv6}/128"
          )
      ) (lib.attrValues (clanLib.selectExports (scope: onFabric scope.machineName && !(allMembers ? ${scope.machineName})) exports))
    );
    fabricOrigins = lib.unique (
      lib.concatMap (value: value.fabric_origin.prefixes or []) (
        lib.attrValues (clanLib.selectExports (scope: onFabric scope.machineName) exports)
      )
    );

    # A member's node addresses: its node_transport export (null
    # without one; the assertion names the member).
    memberAddr = name:
      if allTransportFacts.${name} or null != null
      then {
        inherit (allTransportFacts.${name}) ipv4 ipv6;
      }
      else {
        ipv4 = null;
        ipv6 = null;
      };

    # specs/ingress.md §10.2: the `ingress` instances that read this
    # cluster, by their export
    ingresses = kube.ingress.resolve {
      inherit clanLib exports;
      clusterName = instanceName;
    };
    logReaders = kube.ingress.resolveLogs {
      inherit clanLib exports;
      clusterName = instanceName;
    };
    apiUsers = ingresses ++ logReaders;
    # on the tailnet a reader is its tag
    readerTags = lib.optionals onTailnet (lib.unique (lib.concatMap (reader: reader.tags) logReaders));

    # D301: the users of the groups `network.people` names, from the
    # tailnet's own server
    peopleOf = lib.foldl' (found: value: found // (value.tailnet.people or {})) {} (lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "headscale" && scope.instanceName == settings.network.tailnet) exports));
    unknownPeople = lib.filter (group: !(peopleOf ? ${group})) settings.network.people;
    people = lib.unique (lib.concatMap (group: peopleOf.${group} or []) settings.network.people);

    # The state beacon (D78): one word about this member's data, for
    # the init decider of the clusterInit server.
    beaconPort = 9442 + resolvedCiliumId;

    initMember = lib.findFirst (m: m.settings.clusterInit) null serverMembers;

    # Members with known addresses — pool rendering skips null-addressed
    # members (the address assertions in mkClusterAssertions cover them).
    poolMembers = lib.filter (m: m.ipv4 != null && m.ipv6 != null) (
      map (m: {
        inherit (m) machineName;
        inherit (memberAddr m.machineName) ipv4 ipv6;
      })
      roleMembers
    );

    # --- Resolved identity (§6.2): hashed-default cilium id, resolved
    # dual-stack CIDRs, mesh group. Single source for distro config,
    # Cilium profile, HAProxy ports, and the kube_cluster export.
    resolvedCiliumId = kube.resolveCiliumId {inherit instanceName settings;};
    resolvedCidrs = kube.render.resolveCidrs {
      inherit settings;
      ciliumId = resolvedCiliumId;
    };

    domain =
      if settings.domain != null
      then settings.domain
      else meta.domain;
    # D54: the mesh group is the fabric instance: the clusters of one
    # fabric mesh (fully, or by selective peers). It names the shared
    # ClusterMesh CA.
    # A cluster on a site is a group of its own: the site holds one
    # cluster, and nothing meshes two sites yet (specs/site.md §5).
    # (no transport named: asserted; the name only keeps the vars
    # generators evaluable until the assertion is read)
    meshGroup =
      if transportInstance == null
      then instanceName
      else transportInstance;

    # The site's kind (`lan` or `hcloud`), from the members' exports:
    # null on a fabric. One site, one kind.
    siteKind = let
      kinds = lib.unique (map (facts: facts.site.kind) (lib.filter (facts: facts != null && facts.site != null) (lib.attrValues allTransportFacts)));
    in
      if kinds == []
      then null
      else builtins.head kinds;
    # What the bundle renders for a native site: no pod pool, no BGP
    # objects, Kubernetes IPAM (specs/site.md §4.2).
    native =
      if onSite
      then {kind = siteKind;}
      else null;

    # specs/site.md §4.2 (D148): in an `hcloud` site every node writes
    # its own two pod blocks, and no allocator runs. { <member> =
    # { number; fits; ipv4; ipv6; }; }, empty everywhere else.
    nodeWritesBlocks = onSite && siteKind == "hcloud";
    podBlocks = lib.optionalAttrs nodeWritesBlocks (
      lib.mapAttrs (
        _: facts:
          kube.podBlocks.ofNode {
            podRange4 = resolvedCidrs.podCIDRv4;
            inherit (facts) ipv4;
            inherit (facts.site) prefix6;
          }
      ) (lib.filterAttrs (_: facts: facts != null && facts.ipv4 != null && (facts.site.prefix6 or null) != null) allTransportFacts)
    );
    # The sources a pod of this cluster has. IPv6 pods of an `hcloud`
    # site take their address from their node's own /64: the cluster's
    # IPv6 pod range is then only what the distro's flags need (a
    # dual-stack Service range needs a dual-stack cluster range) and
    # holds no pod.
    podSources = {
      v4 = lib.filter (c: c != null) [resolvedCidrs.podCIDRv4];
      v6 =
        if nodeWritesBlocks
        then lib.sort builtins.lessThan (map (blocks: blocks.ipv6) (lib.attrValues podBlocks))
        else lib.filter (c: c != null) [resolvedCidrs.podCIDRv6];
    };
    # The ranges of the site whose senders the provider vouches for
    # (`network4` of an `hcloud` site): a node address inside them is
    # reached by a pod with the pod's own address, on purpose.
    # specs/site.md §5: what the site's gateway links the cluster to.
    # The machines and the IPv4 pod ranges of the linked sites (a pod
    # keeps its own address toward both; the pods are the mesh peers of
    # D132), and the links themselves, by member.
    siteFactsOf = field: lib.unique (lib.concatMap (facts: lib.optionals (facts != null && facts.site != null) (field facts.site)) (lib.attrValues allTransportFacts));
    siteRemote = {
      nodes = siteFactsOf (site: site.remote.nodes or []);
      pods = siteFactsOf (site: site.remote.pods or []);
    };
    # The links the kernel forwards on, never a Cilium device: a
    # gateway's to other sites, and the nodes' for IPv6 (D260).
    siteKernelLinks = siteFactsOf (site: (site.gatewayLinks or []) ++ lib.optional ((site.nodeLink6 or null) != null) site.nodeLink6.name);
    siteInsideRanges = lib.optionals nodeWritesBlocks (
      lib.unique (lib.concatMap (facts: lib.optionals (facts != null) facts.insideRanges) (lib.attrValues allTransportFacts))
    );

    # --- Data plane (D9/D10/D19/D49/D55): the Cilium-side BGP v2
    # resources and the fabric pool — one resolution seam shared by the
    # bundle, assertions, and the export. The host FRR is owned by
    # routed-fabric (D19); the distro service renders NO routing stack.
    # The node ASN each member's Cilium dials at `::1`: the fabric's
    # allocation (node_transport `asn`). A member without an export is
    # asserted elsewhere.
    # On a site no fabric runs an FRR. A member that is an edge backend
    # there has the BGP instance the `edge` service renders, and its
    # Cilium dials that one (specs/edge-ecmp.md §10; the `edge` export).
    edgeAsns = lib.optionalAttrs onSite (kube.devices.edgeAsns {inherit clanLib exports members;});
    hostAsns =
      lib.filterAttrs (_: asn: asn != null) (
        lib.mapAttrs (_: facts:
          if facts == null
          then null
          else facts.asn)
        allTransportFacts
      )
      // edgeAsns;

    dp = kube.resolveDataPlane {
      inherit instanceName hostAsns;
      inherit settings;
      ciliumId = resolvedCiliumId;
      members = poolMembers;
    };

    # What Cilium announces over BGP. On a fabric: the pod pools and
    # every BGP-delivered pool, from every member. On a site: only the
    # public pools (the entries of the edge instance), and only from the
    # members that are edge backends; no pod pool exists there.
    publicBgpPools = lib.filter (pool: dp.effectivePools.${pool}.public or false) dp.bgpBundle.sharedBgpPoolNames;
    # On the tailnet every node of a cluster with a public pool serves it
    # (lib/public-entry, specs/tailnet-services.md §6).
    publicEntry = import ../public-entry {inherit lib;};
    servesPublic = onTailnet && publicBgpPools != [];
    # the nodes that are entries too: their uplink is no Cilium device
    entryMembers =
      builtins.filter (member:
        kube.devices.edgeUplinks {
          inherit clanLib exports;
          members = [member];
        }
        != [])
      members;
    publicBlocks = lib.concatMap (pool: dp.effectivePools.${pool}.blocks) publicBgpPools;
    # D302: everybody on the tailnet. With `people` (D301) that is each of
    # its groups by name: who leaves them loses the pool, and their devices
    # may still be registered
    privateSources =
      if peopleOf == {}
      then ["autogroup:member"]
      else map (group: "group:${group}") (lib.attrNames (lib.filterAttrs (_: users: users != []) peopleOf));
    # null or the blocks of the pool `private`
    privateBlocks =
      if dp.privatePool == null
      then null
      else dp.privatePool.blocks;
    bgpBundle =
      if onTailnet
      then
        dp.bgpBundle
        // {
          members = [];
          sharedBgpPoolNames = publicBgpPools;
          nodeAsn =
            if servesPublic
            then publicEntry.constants.nodeAsn
            else null;
        }
      else if onSite
      then
        dp.bgpBundle
        // {
          # nothing to announce without a public pool
          members = lib.optionals (publicBgpPools != []) (lib.filter (member: edgeAsns ? ${member}) dp.bgpBundle.members);
          sharedBgpPoolNames = publicBgpPools;
          nodeBgpPoolOwners = {};
          podPools = false;
        }
      else dp.bgpBundle;

    resolvedPools = kube.render.resolvePools {
      inherit settings;
      extraPools = dp.derivedPools;
    };

    # The cluster's transport view (D58): the first member's facts; the
    # cluster MTU is the minimum of the members' derived MTUs (one
    # cilium-config serves all nodes).
    transportProfile = let
      profiles = lib.filter (p: p != null) (lib.attrValues allTransportFacts);
    in
      if profiles == []
      then null
      else
        (builtins.head profiles)
        // {
          mtu = lib.foldl' lib.min 65535 (map (p: p.mtu) profiles);
        };

    # The mesh peers: the other clusters of the same fabric, keyed by
    # cluster name. The bundle renders their published endpoints into
    # the cilium-clustermesh secrets; fleet-checks asserts symmetry,
    # same-group membership and group uniformity (D54/D60).
    peerClusters = let
      all = kube.clustersOf clanLib exports;
      sameGroup = lib.filter (c: !onSite && (c.cluster.network.fabric or null) == meshGroup && c.cluster.name != instanceName) (
        builtins.attrValues all
      );
    in
      lib.listToAttrs (
        map (c: {
          name = c.cluster.name;
          value = c.cluster;
        })
        sameGroup
      );

    # --- ClusterMesh resolution (D60, D83): placement, replicas,
    # VIPs, published endpoints, peer configs, cert SANs.
    meshResolved = kube.mesh.resolve {
      inherit instanceName domain;
      inherit settings;
      members =
        map (m: {
          inherit (m) machineName role settings;
          inherit (memberAddr m.machineName) ipv4 ipv6;
        })
        roleMembers;
      peers = peerClusters;
      inherit (resolvedCidrs) podCIDRv4;
      fabricBlocks = {
        v4 = builtins.elemAt dp.fabricPool.blocks 0;
        v6 = builtins.elemAt dp.fabricPool.blocks 1;
      };
    };

    # The cert SANs (D60) — every exported member address, the published
    # endpoint set and the fan-in name.
    meshSans = {
      dns = meshResolved.sanDns;
      ip = meshResolved.sanIps;
    };

    # kube_cluster export content (§6.2, schemaVersion 1): identity, the
    # facts its consumers read (routed-fabric, edge, mesh peers, the
    # fleet checks) and nothing else. No secrets; every interface option
    # has a default.
    memberExportFacts = lib.listToAttrs (
      map (m: {
        name = m.machineName;
        value = {
          inherit (memberAddr m.machineName) ipv4;
          # the monitoring server reads etcd and the API server on
          # servers only (D97)
          server = m.role == "server";
        };
      })
      roleMembers
    );

    poolExportFacts =
      lib.mapAttrs (name: p: {
        inherit (p) blocks;
        public = p.public or false;
        inherit (dp.effectivePools.${name}) delivery;
        # D75: routed-fabric lets only the owner originate a node-bgp
        # pool. resolvePools keeps blocks and selector only, so the
        # owner comes from the declared pool.
        owner = dp.effectivePools.${name}.owner or null;
      })
      resolvedPools;
  in {
    exports = mkExports {
      # Its tags, and what the members need of each other. Pods reach
      # pods and nodes by their own address: no source NAT between nodes.
      ${
        if onTailnet
        then "tailnet"
        else null
      } = kube.tailnet.export {
        tags = tailnetTags;
        isServer = (roles.server.machines or {}) ? ${machine.name};
        inherit kubeapiPort beaconPort resolvedCidrs privateBlocks privateSources;
        inherit (settings.network) people;
        supervisorPort =
          if distro.supervisor
          then supervisorPort
          else null;
      };
      kube_cluster = {
        schemaVersion = 1;
        name = instanceName;
        apiPort = kubeapiPort;
        ciliumId = resolvedCiliumId;
        network = {
          inherit
            (resolvedCidrs)
            podCIDRv4
            podCIDRv6
            serviceCIDRv4
            serviceCIDRv6
            ;
          inherit (settings.network) fabric site nativeRoutingCIDRv4 nativeRoutingCIDRv6;
        };
        # D54: null = full peering among the clusters of the fabric; an
        # explicit list names selective peers (symmetric, non-transitive).
        mesh = {
          inherit
            (settings.mesh)
            group
            peers
            maxConnectedClusters
            ;
          # D60, D83: peers dial the internal VIP.
          exposure.vip4 = meshResolved.vip4;
        };
        members = memberExportFacts;
        pools = poolExportFacts;
        inherit (dp.exportFacts) bgp fabric;
      };
    };

    nixosModule = {
      config,
      pkgs,
      ...
    }: let
      role =
        if (roles.server.machines or {}) ? ${machine.name}
        then "server"
        else "agent";
      isServer = role == "server";
      isElastic = elasticMembers ? ${machine.name};
      machineSettings = (elasticMembers // allMembers).${machine.name}.settings;
      # in a script's double quotes
      nodeNameInShell =
        if isElastic
        then elastic.nameInShell
        else machine.name;
      # Mode scoping (N4): rendered only in the instance's modes.
      modeActive = modeScope.active config machineSettings.modes;

      # --- Per-node kube-apiserver / supervisor load balancer -------
      # EVERY node runs a local haproxy whose fronts bind loopback only
      # (D76, specs/kube.md). The kubeapi FQDN resolves to
      # loopback via /etc/hosts, so the kubelet bootstrap, Cilium's API
      # endpoint (k8sServiceHost) and every joining server/agent all go
      # through the local LB, which balances across the servers' node
      # addresses with TLS /readyz healthchecks. The apiserver owns
      # :6443 (and an rke2 supervisor :9345), so the LB listens on the
      # derived ports (7442 + resolved cilium.id, +1000 — unique per
      # cluster on one machine). k3s serves joins on the API port: one
      # front.
      kubeapiAddr = "kubeapi-${instanceName}.${domain}";
      haproxyKubeapiPort = 7442 + resolvedCiliumId;
      # rke2: an agent's tunnel to the servers (`kubectl logs` and `exec`
      # ride it) dials every server's node address on the PORT of the
      # agent's join URL (`rke2-hostile` on the prototype: `Connecting
      # to proxy url="wss://<server>:8443/v1-rke2/connect"`, then a
      # timeout). An agent has no supervisor of its own, so its front
      # takes the supervisor's real port on loopback: the tunnel then
      # dials <server>:9345, the firewall row `supervisor`. A server
      # keeps the derived port: its own supervisor owns 9345.
      haproxySupervisorPort =
        if distro.supervisor && !isServer
        then supervisorPort
        else haproxyKubeapiPort + 1000;

      ownAddr = memberAddr machine.name;
      nodeIPv4 = ownAddr.ipv4;
      nodeIPv6 = ownAddr.ipv6;

      ownTransport = allTransportFacts.${machine.name} or null;
      # Every datapath interface of this machine (D58: the transport's
      # exported interfaces — the fabric loopback and one per fabric
      # adjacency). Empty only without an export (asserted).
      transportInterfaces =
        if ownTransport != null
        then ownTransport.interfaces
        else [];
      # DP-S1: the Cilium devices that are no fabric link of any member
      # (`devices` is one cluster-wide list; Cilium and the source
      # filter skip a named link a node lacks): underlay and uplink
      # links, an edge tunnel. They carry outside senders.
      outsideDevices = let
        fabricOfAll = lib.concatMap (facts: lib.optionals (facts != null) facts.interfaces) (lib.attrValues allTransportFacts);
      in
        lib.subtractLists fabricOfAll (lib.filter (device: device != "") (lib.splitString " " (ciliumProfile.devices or "")));
      # ... and what no sender on them may claim to be: a fabric
      # address, a member, a pod, a fabric origin.
      insideSources = lib.unique (
        lib.concatMap (facts: lib.optionals (facts != null) facts.insideRanges) (lib.attrValues allTransportFacts)
        ++ lib.concatMap (
          m: let
            addr = memberAddr m.machineName;
          in
            lib.optional (addr.ipv4 != null) "${addr.ipv4}/32" ++ lib.optional (addr.ipv6 != null) "${addr.ipv6}/128"
        )
        roleMembers
        ++ podSources.v4
        ++ podSources.v6
        ++ fabricOrigins
      );

      # haproxy backend list: one entry per server-role member, both
      # families. Servers list THEMSELVES normally and the remote
      # servers as backups (local-first; option allbackups keeps the
      # cluster reachable through the backups when the local apiserver
      # is down); agents list every server plain.
      haproxyBackends =
        map (
          m: let
            addr = memberAddr m.machineName;
          in {
            name = m.machineName;
            inherit (addr) ipv4;
            # The control plane of an `hcloud` site is IPv4 only: on the
            # private network, with no tunnel under it (D232)
            ipv6 =
              if nodeWritesBlocks
              then null
              else addr.ipv6;
            backup = isServer && m.machineName != machine.name;
          }
        )
        serverMembers;

      # The node firewall matrix of this machine (D76,
      # lib/kube-cluster/firewall.nix): its rows, and the addresses of
      # each source class. Two gates read them (D151): the nftables
      # input rules and, on a site, Cilium's host policy.
      firewallRows = let
        nonNull = lib.filter (x: x != null);
        scrapedPorts = lib.optionals onTailnet (lib.unique (lib.concatMap (scraper: scraper.hostPorts) hostServices.scrapers));
      in
        kube.render.firewallMatrix {
          inherit isServer kubeapiPort supervisorPort beaconPort;
          inherit (distro) supervisor;
          inherit (settings.firewall) kubeletFromPods;
          apiFromReaders = readerTags != [];
          apiFromPeople = onTailnet && people != [];
          metricsFromScrapers = onTailnet && lib.any (scraper: scraper.kubeMetrics) hostServices.scrapers;
          # DP-K20: a scraper reads the declared node ports;
          # DP-K24: pods reach a host service of THIS node
          hostServiceRows =
            # D97: tier B adds the kubelet on every node and
            # the API server on a server
            map (scraper: {
              name = "scrape-${scraper.machine}";
              ports = lib.unique (scraper.hostPorts ++ lib.optionals scraper.kubeMetrics ([10250] ++ lib.optional isServer kubeapiPort));
              from = ["scraper-${scraper.machine}"];
            }) (builtins.filter (scraper: !onTailnet && scraper.address != null && scraper.machine != machine.name) hostServices.scrapers)
            # on the tailnet a scraper is its tag
            ++ lib.optional (scrapedPorts != []) {
              name = "scrape";
              ports = scrapedPorts;
              from = ["scrapers"];
            }
            ++ map (endpoint: {
              name = "host-service-${endpoint.name}";
              ports = [endpoint.port];
              inherit (endpoint) protocol;
              from = ["pods"];
              # the fabric address only: the Cilium policy
              # judges the namespace on a node address, and an
              # underlay address is no Cilium device (K20)
              to = {
                v4 = nonNull [endpoint.address.ipv4];
                v6 = nonNull [endpoint.address.ipv6];
              };
            }) (builtins.filter (endpoint: endpoint.machine == machine.name && endpoint.address != null) hostServices.endpoints)
            # D260: the other nodes dial this node's link for IPv6, on
            # its private address: the link's own packets are IPv4
            ++ lib.optional (ownNodeLink6 != null) {
              name = "node-ipv6";
              ports = [ownNodeLink6.port];
              protocol = "udp";
              from = ["members"];
              to = {
                v4 = [ownTransport.ipv4];
                v6 = [];
              };
            }
            # specs/ingress.md §10.2: an entry machine reads the API, and
            # so does a reader of proxy logs
            ++ lib.optional (isServer && apiUsers != [] && readerTags == []) {
              name = "ingress-api";
              ports = [kubeapiPort];
              from = ["ingressEntries"];
            };
        };
      firewallSources = let
        nonNull = lib.filter (x: x != null);
        addrs = ms: let
          all = map (m: memberAddr m.machineName) ms;
        in
          # found at run time: the guard table of ./tailnet.nix holds them
          # and drops every other sender first
          if onTailnet
          then lib.mapAttrs (_: range: [range]) kube.tailnet.ranges
          else {
            v4 = nonNull (map (a: a.ipv4) all);
            v6 = nonNull (map (a: a.ipv6) all);
          };
      in
        {
          members = addrs roleMembers;
          servers = addrs serverMembers;
          scrapers = addrs [];
          readers = addrs [];
          people = addrs [];
          ingressEntries = {
            v4 = lib.unique (lib.concatMap (i: i.addresses.v4) apiUsers);
            v6 = lib.unique (lib.concatMap (i: i.addresses.v6) apiUsers);
          };
          pods = podSources;
          # D96: Hubble Relay dials every node of the mesh
          # group from its pod, which keeps its own address
          # toward the native ranges
          meshPods = {
            v4 = lib.unique (nonNull ([resolvedCidrs.podCIDRv4] ++ map (peer: peer.network.podCIDRv4 or null) (builtins.attrValues peerClusters)));
            v6 = lib.unique (nonNull (podSources.v6 ++ map (peer: peer.network.podCIDRv6 or null) (builtins.attrValues peerClusters)));
          };
        }
        // lib.listToAttrs (map (scraper: {
          name = "scraper-${scraper.machine}";
          value = {
            v4 = [scraper.address.ipv4];
            v6 = [scraper.address.ipv6];
          };
        }) (builtins.filter (scraper: scraper.address != null) hostServices.scrapers));
      # specs/site.md §6: in an `hcloud` site a family's true senders
      # arrive on one link only. IPv4 members and pods are true on the
      # node link (the provider's source check), IPv6 ones on the nodes'
      # WireGuard link (their key, D260). A member or a pod as a source
      # on the public card is no member. null: every transport link for
      # both families (a fabric, a `lan` site).
      nodeLink =
        if ownTransport != null
        then ownTransport.directRoutingDevice
        else null;
      # this machine's links to other sites (a gateway): no public link
      ownGatewayLinks =
        if ownTransport != null && ownTransport.site != null
        then ownTransport.site.gatewayLinks or []
        else [];
      ownNodeLink6 =
        if ownTransport != null && ownTransport.site != null
        then ownTransport.site.nodeLink6 or null
        else null;
      ownNodeLinks6 = lib.optional (ownNodeLink6 != null) ownNodeLink6.name;
      remoteSources = siteRemote.nodes ++ siteRemote.pods;
      publicLinks = lib.optionals (nodeWritesBlocks && nodeLink != null) (lib.subtractLists ([nodeLink] ++ ownGatewayLinks ++ ownNodeLinks6) transportInterfaces);
      matrixLinks =
        if nodeWritesBlocks && nodeLink != null
        then {
          v4 = [nodeLink];
          v6 = ownNodeLinks6;
        }
        else null;
      # D151: Cilium's host policy, the second gate of a node on a site,
      # from the rows above. A class is an identity there, never an
      # address: Cilium names a node `remote-node` whatever its role, so
      # `servers` is every node of the cluster for this gate (the
      # nftables rows keep the servers' addresses). A class that is
      # neither a node nor a pod (a scraper, a mesh peer's pods) keeps
      # its addresses.
      hostPolicyMode =
        if onSite
        then settings.firewall.hostPolicy
        else "off";
      hostPolicy = let
        hostCidr = address:
          if lib.hasInfix "/" address
          then address
          else if lib.hasInfix ":" address
          then "${address}/128"
          else "${address}/32";
        nodes = [{fromEntities = ["host" "remote-node"];}];
        edgeSessions = kube.devices.edgeSessionSources {
          inherit clanLib exports;
          machineName = machine.name;
        };
        ownPods = [
          {
            fromEndpoints = [
              {
                matchLabels."io.cilium.k8s.policy.cluster" = instanceName;
                matchExpressions = [
                  {
                    key = "io.kubernetes.pod.namespace";
                    operator = "Exists";
                  }
                ];
              }
            ];
          }
        ];
        cidrs = list: lib.optional (list != []) {fromCIDR = map hostCidr list;};
        fw = config.networking.firewall;
        perLink = lib.attrValues fw.interfaces;
      in
        kube.render.hostPolicy {
          name = "clan-host-firewall";
          labels = manifestLabels;
          rows =
            firewallRows
            # D173: an edge backend's borders speak BGP and BFD to it on
            # its edge tunnels, which are Cilium devices. The `edge`
            # service opens the two ports in nftables by source, so they
            # are no row of the matrix: without these two an enforced
            # policy drops the sessions and every entry with them.
            ++ lib.optionals (edgeSessions != []) [
              {
                name = "edge-bgp";
                ports = [179];
                from = ["edgeBorders"];
              }
              {
                name = "edge-bfd";
                ports = [3784];
                protocol = "udp";
                from = ["edgeBorders"];
              }
            ];
          selectors =
            lib.mapAttrs (_: source: cidrs (source.v4 ++ source.v6)) firewallSources
            // {
              members = nodes;
              servers = nodes;
              pods = ownPods;
              # The border end of a tunnel is an address of another
              # machine's VRF, or of this machine's own (the self
              # link): no node address Cilium knows, so it is named by
              # address. `host` covers a Cilium that takes the self
              # link's border end for the node itself.
              edgeBorders = cidrs edgeSessions ++ [{fromEntities = ["host"];}];
              meshPods = ownPods ++ cidrs (lib.subtractLists (podSources.v4 ++ podSources.v6) (firewallSources.meshPods.v4 ++ firewallSources.meshPods.v6));
            };
          # what this machine's NixOS firewall opens to every sender (the
          # sshd ports are among them)
          open = {
            tcp = fw.allowedTCPPorts ++ fw.allowedTCPPortRanges ++ lib.concatMap (link: link.allowedTCPPorts ++ link.allowedTCPPortRanges) perLink;
            udp = fw.allowedUDPPorts ++ fw.allowedUDPPortRanges ++ lib.concatMap (link: link.allowedUDPPorts ++ link.allowedUDPPortRanges) perLink;
          };
        };
      # specs/site.md §6: the source filter on a site's own links. A
      # site has no link whose senders are all true, so the filter
      # cannot tell another node from a forger. What it still knows:
      # nothing arrives from outside with one of this node's own
      # addresses (lib/guards' own-address rule: Cilium would name the
      # sender `host`), and on an `hcloud` site nothing arrives on the
      # public card with a source of the private network, of an IPv4
      # pod, or of this node's own /64.
      #   - `lan`: the node link. The other members' addresses and the
      #     pod ranges are at home there and pass (a forged one is the
      #     stated limit, D170).
      #   - `hcloud`: the public link. Nodes and pods speak to each other
      #     on the node link by IPv4 and on the nodes' WireGuard link by
      #     IPv6 (D260), so no sender on the public card is a node or a
      #     pod: every node's /64 is dropped, and with it the internet
      #     that forges one (D232). The node link is the provider's to
      #     check; a sender on the WireGuard link is proven by its key.
      siteFilter = let
        others = lib.filter (m: m.machineName != machine.name) roleMembers;
        otherFacts = lib.filter (facts: facts != null) (map (m: allTransportFacts.${m.machineName}) others);
      in
        # On the tailnet WireGuard proves every sender on its link, and the
        # guard table (./tailnet.nix) refuses a tailnet source on any other
        # one. No member's address is known here to let it pass.
        if !onSite || onTailnet || nodeLink == null
        then {
          links = [];
          deny = [];
          allow = {};
        }
        # A sender of a linked site (specs/site.md §5) is true only
        # where the gateway hands it on: never on the public card of a
        # cloud node, and on a LAN's node link only for a machine that
        # is not the gateway itself (the gateway takes them from its
        # link). On a LAN the filter cannot tell the gateway from a
        # forger: the stated limit of §6.1.
        else if nodeWritesBlocks
        then {
          links = publicLinks;
          deny = lib.filter (prefix: prefix != null) (map (facts: facts.site.prefix6 or null) ([ownTransport] ++ otherFacts)) ++ remoteSources;
          allow = {};
        }
        else {
          links = [nodeLink];
          deny = remoteSources;
          allow.${nodeLink} =
            lib.concatMap (facts: lib.optional (facts.ipv4 != null) "${facts.ipv4}/32" ++ lib.optional (facts.ipv6 != null) "${facts.ipv6}/128") otherFacts
            ++ podSources.v4
            ++ podSources.v6
            ++ lib.optionals (ownGatewayLinks == []) remoteSources;
        };

      isInit = initMember != null && machine.name == initMember.machineName;
      # DP-K27: the one packet the node firewall lets pass for Cilium's L7
      # proxy (probe 1206 P9, P10)
      ciliumProxyRule = "meta mark and 0x00000f00 == 0x00000200 socket transparent 1 accept";
      joinUrl = "https://${kubeapiAddr}:${toString (
        if distro.supervisor
        then haproxySupervisorPort
        else haproxyKubeapiPort
      )}";

      # Invariant 7: the node's labels, topology defaulting to the
      # instance name (empty overrides are eval-asserted in
      # mkClusterAssertions). One source with the mesh placement.
      computedNodeLabels = lib.mapAttrsToList (k: v: "${k}=${v}") (
        lib.filterAttrs (_: value: value != null) (
          kube.mesh.effectiveLabels {
            inherit instanceName role;
            # the image's name says nothing of a machine made from it
            machineName =
              if isElastic
              then null
              else machine.name;
            settings = machineSettings;
          }
          // lib.optionalAttrs isElastic {${elastic.label} = "true";}
        )
      );

      # The canonical Cilium profile (§6.4) with the admin's
      # cilium.helmValues folded in — translated into bundle patches by
      # profilePatches (never re-run through helm, D26). The datapath
      # mode/protocol/MTU/devices derive from the node_transport
      # export (D58) — admin overrides cannot contradict them
      # (post-merge validated in mkCiliumValues).
      ciliumProfile = kube.render.mkCiliumValues {
        inherit settings instanceName;
        ciliumId = resolvedCiliumId;
        memberCount = builtins.length members;
        transportFacts = {
          # Devices cover EVERY cluster member's datapath interfaces
          # (one cilium-config serves all nodes, §6.4/D51); the MTU is
          # the cluster-wide minimum (transportProfile). null only
          # without an export (asserted).
          # Not a border's uplink (the entry kind `ecmp`): on a site
          # it is a transport link (the public one of an `hcloud`
          # node), and it is steered into the edge VRF instead
          # (specs/edge-ecmp.md §4 item 1, D173).
          # Not a gateway's link to another site either: the kernel
          # forwards there, judged by the site's own table
          # (specs/site.md §5), nor the nodes' link for IPv6 (D260).
          # Their MTU still counts (`mtu` below).
          interfaces = lib.unique (
            lib.subtractLists (edgeUplinks ++ siteKernelLinks) (lib.concatMap (p: p.interfaces) (lib.filter (p: p != null) (lib.attrValues allTransportFacts)))
            ++ extraDevices
            ++ lib.optionals servesPublic ([publicEntry.constants.tunnel publicEntry.constants.selfCiliumLink] ++ publicEntry.constants.replyLinks)
          );
          directRoutingDevice =
            if ownTransport != null
            then ownTransport.directRoutingDevice
            else null;
          mtu =
            if transportProfile == null
            then null
            else if servesPublic
            then publicEntry.innerMtu transportProfile.mtu
            else transportProfile.mtu;
        };
        k8sServiceHost = kubeapiAddr;
        k8sServicePort = haproxyKubeapiPort;
        nodePortRanges = lib.optionals onTailnet (lib.attrValues kube.tailnet.ranges);
        # D69: NodePorts answer on the members' node addresses only.
        nodeAddresses = lib.concatMap (
          name: let
            addr = memberAddr name;
          in
            lib.filter (a: a != null) [
              addr.ipv4
              addr.ipv6
            ]
        ) (lib.attrNames allMembers);
      };

      manifestLabels = kube.render.mkManifestLabels {inherit instanceName;};

      # DP-K7: what other services mark as off limits for pods (a
      # router's zones that are no part of the fabric), on any machine
      # of the clan
      offLimits = lib.unique (
        lib.concatMap (value: value.router.offLimits or []) (
          lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "router") exports)
        )
      );
      # The guard policies: a file on every node and an API object
      # (DP-K1, DP-K10)
      # specs/host-services.md (DP-K20, DP-K24): what the fleet's host
      # services ask of this cluster
      hostServices = kube.hostServices.resolve {
        inherit clanLib exports;
        clusterName = instanceName;
        members = builtins.attrNames allMembers;
        inherit onTailnet;
      };
      guardPolicies = kube.render.mkGuardPolicies {
        inherit manifestLabels offLimits;
        # a node is no outsider: Cilium matches it by its identity, never
        # by an address (specs/ingress.md §11, hole 9)
        ingressEntries = builtins.filter (entry: !(allMembers ? ${entry.machine})) (kube.ingress.gateEntries {publicIPv6 = nodeWritesBlocks;} ingresses);
        # D132: the pods of the linked sites' clusters (the mesh peers)
        # reach a pod as the cluster's own do; their machines do not
        adminSources = adminSources ++ siteRemote.pods;
        hostEndpoints = builtins.filter (endpoint: endpoint.address != null) hostServices.endpoints;
        tailnetRanges =
          if privateBlocks == null
          then null
          else lib.attrValues kube.tailnet.ranges;
      };

      # The kubenix bootstrap bundle (D26 layer 2, D40). Evaluated only
      # on the clusterInit node (the writer).
      bundle = kube.render.mkBundle {
        inherit
          pkgs
          instanceName
          manifestLabels
          ;
        inherit settings;
        kubenixSrc = inputs.kubenix;
        baseManifest = ciliumRelease.manifest;
        inherit native;
        profile = ciliumProfile;
        pools = resolvedPools;
        podIPCidr = resolvedCidrs.clusterCidr;
        inherit (resolvedCidrs) clusterDNS;
        coreDNSImage = coreDNSImageRef;
        memberCount = builtins.length (lib.attrNames allMembers);
        k8sServiceHost = kubeapiAddr;
        k8sServicePort = haproxyKubeapiPort;
        bgp = bgpBundle;
        mesh = meshResolved;
        privateRoutes = privateBlocks != null;
        inherit guardPolicies;
        inherit (ciliumLib) staticPolicyPath;
        # specs/topolvm.md §4.2: TopoLVM's objects, Nix-owned like
        # Cilium's (D43, D155)
        extraObjects =
          kube.ingress.objects {
            instances = ingresses;
            labels = kube.render.mkManifestLabels {
              inherit instanceName;
              component = "ingress";
            };
          }
          ++ kube.developers.objects {
            inherit (settings.podSecurity) enforce;
            # before its var exists a developer is nobody
            users = lib.filter (user: user != "") (map (developer:
                lib.trim (clanLib.getPublicValue {
                  generator = kube.developers.generatorName instanceName developer;
                  file = "user";
                  flake = directory;
                  default = "";
                }))
              settings.developers);
            labels = kube.render.mkManifestLabels {
              inherit instanceName;
              component = "developers";
            };
          }
          ++ kube.ingress.logObjects {
            readers = logReaders;
            labels = kube.render.mkManifestLabels {
              inherit instanceName;
              component = "ingress-logs";
            };
          }
          ++ lib.optionals topolvmCfg.enable (kube.topolvm.objects {
            orgLib = inputs.org-pkgs.lib;
            inherit settings;
            inherit (kube.render) normalizeDoc;
            nodeNames = builtins.attrNames topolvmNodes;
            labels = kube.render.mkManifestLabels {
              inherit instanceName;
              component = "topolvm";
            };
            snapshotController = topolvmSnapshotController;
            webhookSecretName = topolvmSecretName;
            # the webhook's CA is public: read from the shared var at
            # evaluation, never the key
            caBundle = lib.trim (clanLib.getPublicValue {
              generator = topolvmGenerator;
              file = "ca-bundle";
              flake = directory;
              default = "";
            });
          });
        # B12: the admin kubeconfig's user, read from the shared public
        # var; before the var exists no binding renders (the distro's
        # own kubeconfig still works on every server)
        adminUser = let
          user = lib.trim (clanLib.getPublicValue {
            generator = "kube-admin-kubeconfig-${instanceName}";
            file = "user";
            flake = directory;
            default = "";
          });
        in
          if user == ""
          then null
          else user;
        # DP-K24: no Service and no pod takes a port a host service owns
        # on a node
        hostPorts = lib.unique (map (endpoint: endpoint.port) (builtins.filter (endpoint: endpoint.onNode) hostServices.endpoints));
        # D97: a scraper reads the kubelet and API metrics (tier B)
        metricsReader = lib.any (scraper: scraper.kubeMetrics) hostServices.scrapers;
        # DP-K22: the Leases of the floating-ip instances whose
        # candidates are members of this cluster
        nodeLeases = lib.unique (
          lib.concatMap (
            value:
              lib.optional ((value.floating_ip.lease or null) != null && lib.any (name: allMembers ? ${name}) (value.floating_ip.candidates or [])) {
                name = value.floating_ip.lease;
                nodes = builtins.filter (name: allMembers ? ${name}) value.floating_ip.candidates;
              }
          ) (lib.attrValues (clanLib.selectExports (scope: scope.serviceName == "floating-ip") exports))
        );
        # D78: who may reach a Service front. The default ranges of a
        # Service without its own are the least: the pod CIDRs. A
        # Service may name more, inside the allowed sources.
        # DP-K13: the defaults name no member, so a machine that joins
        # later changes nothing: they are the pod CIDRs. A member or a
        # pod is translated at connect() and never judged by ranges, and
        # with the traffic policy Local no front forwards through
        # another member. No fabric range: it would admit every fabric
        # member, also one that is no member of the cluster (K13).
        # The allowed set adds what a Service may name: the members'
        # node addresses, the `client` and `admin` leaves of the fabric
        # (DP-F21; a `member` leaf never), the fabric's origins, the
        # mesh peers and the declared sources.
        # DP-K12: the admission policies render always.
        serviceSources = let
          members =
            lib.concatMap (
              m: let
                addr = memberAddr m.machineName;
              in
                lib.optional (addr.ipv4 != null) "${addr.ipv4}/32" ++ lib.optional (addr.ipv6 != null) "${addr.ipv6}/128"
            )
            roleMembers;
          defaults = podSources.v4 ++ podSources.v6;
        in {
          inherit defaults;
          allowed = lib.unique (defaults ++ members ++ leafSources ++ fabricOrigins ++ meshResolved.sourceRanges ++ settings.serviceSources.allowed);
          private =
            if privateBlocks == null
            then null
            else {
              pool = dp.privatePool.name;
              ranges = lib.attrValues kube.tailnet.ranges;
            };
        };
        # DP-K21: a requested address lies in the pool the Service names
        admissionPools =
          lib.mapAttrs' (poolName: pool:
            lib.nameValuePair poolName {
              inherit (pool) blocks public;
            })
          resolvedPools;
        refuseHelmCharts = distro.refuseHelmCharts or false;
        # DP-K25: a pod keeps its own address toward a pod, a fabric
        # member and a mesh peer (the native ranges and the fabric's
        # ranges, and the mesh VIPs of its peers: DP-K8); toward the
        # outside it leaves with its node's address
        nonMasqueradeCIDRs = lib.unique (
          [
            ciliumProfile.ipv4NativeRoutingCIDR
            ciliumProfile.ipv6NativeRoutingCIDR
          ]
          ++ lib.concatMap (facts: lib.optionals (facts != null) facts.insideRanges) (lib.attrValues allTransportFacts)
          # D152: a pod crosses to a linked site with its own address
          ++ siteRemote.nodes
          ++ siteRemote.pods
          ++ map (vip: "${vip}/32") meshResolved.peerVips
          # D284: a host service on the tailnet knows a pod by its address,
          # and the policy there lets no node in its place
          ++ lib.optionals onTailnet (lib.concatMap (endpoint: ["${endpoint.address.ipv4}/32" "${endpoint.address.ipv6}/128"]) (builtins.filter (endpoint: endpoint.address != null) hostServices.endpoints))
        );
        inherit (ciliumLib) ipMasqConfigMap;
      };

      # R10 (owner, 2026-12-08): the default is the newest Kubernetes
      # minor that every pinned component supports (org-pkgs
      # lib.versions.defaultMinor: Cilium 1.20 lists 1.33 to 1.36)
      k8sVersions = inputs.org-pkgs.lib.versions;
      effectivePackage =
        if settings.packages.${name} != null
        then settings.packages.${name}
        else pkgs."${name}_${lib.replaceStrings ["."] ["_"] k8sVersions.defaultMinor}";
      packageMinor = lib.versions.majorMinor effectivePackage.version;

      artifactPackages = inputs.org-pkgs.packages.${pkgs.stdenv.hostPlatform.system};

      # The Cilium release this machine runs: the instance's
      # cilium.version, through the per-machine seam
      # clan.kubeClusters.<instance>.ciliumVersion (an upgrade test sets
      # the seam in a specialisation).
      ciliumVersion = config.clan.kubeClusters.${instanceName}.ciliumVersion;
      # A cluster on a site runs the `native` profile of org-pkgs
      # (Kubernetes IPAM, no pool announced to an FRR); a cluster on a
      # fabric the default one. One image set serves both.
      ciliumRelease =
        if onSite
        then ciliumLib.profiles.native.release ciliumVersion
        else ciliumLib.release ciliumVersion;
      ciliumPins = ciliumVersions.releases.${ciliumVersion};

      imageArchSuffix =
        if pkgs.stdenv.hostPlatform.isx86_64
        then "amd64"
        else if pkgs.stdenv.hostPlatform.isAarch64
        then "arm64"
        else throw "${name}/${instanceName}: unsupported platform ${pkgs.stdenv.hostPlatform.system}";

      # The artifact flake publishes the digest-pinned Cilium tarballs
      # matching the bundle's manifest for each supported system.
      ciliumImages = map (name: artifactPackages.${name}) ciliumRelease.imagePackageNames;

      coreDNSImages = [artifactPackages.image-coredns];

      # specs/topolvm.md: TopoLVM, off unless the cluster names it
      # (D155). The artifacts are org-pkgs': the manifest variants, the
      # images, `pkgs.lvmd`, the snapshot controller.
      topolvmCfg = settings.storage.topolvm;
      topolvmLib = inputs.org-pkgs.lib.topolvm;
      snapshotControllerLib = inputs.org-pkgs.lib.snapshot-controller;
      topolvmPins = import (inputs.org-pkgs + "/pkgs/topolvm/versions.nix");
      snapshotControllerPins = import (inputs.org-pkgs + "/pkgs/snapshot-controller/versions.nix");
      # what the distro record says of TopoLVM; null: not built there
      topolvmSupport = distro.topolvm or null;
      # machine name -> its device classes
      topolvmNodes = kube.topolvm.nodesOf roleMembers;
      topolvmClasses = lib.optionals topolvmCfg.enable (topolvmNodes.${machine.name} or []);
      topolvmExtender = topolvmCfg.enable && topolvmCfg.scoring == "extender";
      # the distro ships no snapshot controller: the bundle brings it
      topolvmSnapshotController = topolvmCfg.enable && topolvmCfg.snapshots && (topolvmSupport.snapshotController or false);
      topolvmSecretName = topolvmLib.renderDefaults.webhookSecretName;
      topolvmGenerator = "kube-topolvm-webhook-${instanceName}";
      lvmdUnit = "lvmd-${instanceName}";
      # D175: one way to score a node by free space per cluster
      topolvmSchedulerArgs = lib.optionals topolvmCfg.enable (kube.topolvm.schedulerArgs {
        inherit settings;
        minor = packageMinor;
        gate = topolvmLib.storageCapacityScoringGate;
        configFile = pkgs.writeText "${name}-${instanceName}-kube-scheduler.yaml" (builtins.toJSON (kube.topolvm.schedulerConfig {
          inherit (topolvmLib.scheduler) extender;
          kubeconfig = topolvmSupport.schedulerKubeconfig;
        }));
      });
      topolvmImages =
        lib.optionals topolvmCfg.enable (map (name: artifactPackages.${name}) topolvmLib.imagePackageNames)
        ++ lib.optionals topolvmSnapshotController (map (name: artifactPackages.${name}) snapshotControllerLib.imagePackageNames);

      defaultImages =
        [
          (distro.imagesPackage {
            package = effectivePackage;
            arch = imageArchSuffix;
          })
        ]
        ++ ciliumImages
        ++ coreDNSImages
        ++ topolvmImages;

      # The pinned repo/tag/digest triples behind the preloaded
      # tarballs — the bundle references images digest-pinned
      # (repo:tag@digest), which containerd only resolves via a
      # name@digest alias (mkImageDigestAliases).
      pinnedImageTriples =
        map (img: {inherit (img) repo tag digest;}) ciliumPins.images
        ++ [
          {inherit (corednsVersions) repo tag digest;}
        ]
        ++ lib.optionals topolvmCfg.enable (map (img: {inherit (img) repo tag digest;}) topolvmPins.images)
        ++ lib.optionals topolvmSnapshotController (map (img: {inherit (img) repo tag digest;}) snapshotControllerPins.images);

      effectiveImages =
        if settings.packages.images != []
        then settings.packages.images
        else defaultImages;

      serverTokenPath =
        config.clan.core.vars.generators."kube-server-token-${instanceName}".files.server-token.path;
      agentTokenPath =
        if isElastic
        then elastic.files.token
        else config.clan.core.vars.generators."kube-agent-token-${instanceName}".files.agent-token.path;

      # --- HAProxy healthcheck material (vars) ---------------------
      # The kube-haproxy-<instance> shared generator renders the
      # kube-apiserver healthcheck client cert (signed by the PKI's
      # client CA). The stats page is read-only on loopback (K15).
      haproxyHealthcheckFiles = config.clan.core.vars.generators."kube-haproxy-${instanceName}".files;

      haproxyConfig = kube.render.mkHaproxyConfig {
        inherit
          instanceName
          nodeIPv4
          nodeIPv6
          ;
        inherit kubeapiPort;
        lbKubeapiPort = haproxyKubeapiPort;
        lbSupervisorPort = haproxySupervisorPort;
        enableSupervisor = distro.supervisor;
        backends = haproxyBackends;
        runtimeServers = onTailnet;
        caCrtPath =
          if isElastic
          then elastic.files.apiCa
          else haproxyHealthcheckFiles."kubeapi-ca.crt".path;
        clientPemPath =
          if isElastic
          then elastic.files.apiClient
          else haproxyHealthcheckFiles."kubeapi-client.pem".path;
        healthCheckSni = kubeapiAddr;
      };

      # Every packaged add-on of the distro is off (DP-K15); the list is
      # the distro's own (services/<distro>).
      inherit (distro) disabledAddons;
      flagArgs = lib.mapAttrsToList (flag: value: "${flag}=${value}");
      # the distro's own kubelet flags first, then the operator's
      # allowlisted ones (`kubelet.args`)
      kubeletArgConfig = owned:
        lib.optionalAttrs (owned ? kubelet-arg || settings.kubelet.args != {}) {
          kubelet-arg = (owned.kubelet-arg or []) ++ flagArgs settings.kubelet.args;
        };

      # D78 (owner decision O4): the Pod Security default of every
      # namespace, and the audit policy. Real files (mode set), never
      # links into /etc/static: rke2 mounts them into the API server's
      # static pod.
      podSecurityFile = "/etc/rancher/${name}/pod-security.yaml";
      auditPolicyFile = "/etc/rancher/${name}/audit-policy.yaml";
      auditLogPath = "${dataDir}/server/logs/audit.log";
      podSecurityConfig = builtins.toJSON {
        apiVersion = "apiserver.config.k8s.io/v1";
        kind = "AdmissionConfiguration";
        plugins = [
          {
            name = "PodSecurity";
            configuration = {
              apiVersion = "pod-security.admission.config.k8s.io/v1";
              kind = "PodSecurityConfiguration";
              defaults = {
                inherit (settings.podSecurity) enforce;
                enforce-version = "latest";
                warn = "restricted";
                warn-version = "latest";
                audit = "restricted";
                audit-version = "latest";
              };
              exemptions = {
                usernames = [];
                runtimeClasses = [];
                namespaces = ["kube-system"];
              };
            };
          }
        ];
      };
      # who did what to which object, never a body; the health probes
      # (HAProxy asks /readyz every 5 s) are not logged
      auditPolicy = builtins.toJSON {
        apiVersion = "audit.k8s.io/v1";
        kind = "Policy";
        omitStages = ["RequestReceived"];
        rules = [
          {
            level = "None";
            nonResourceURLs = [
              "/healthz*"
              "/readyz*"
              "/livez*"
            ];
          }
          {level = "Metadata";}
        ];
      };

      # registries.yaml (`registries`): the hosts whose password is a
      # clan vars prompt, and where each password lives on the machine
      registryFileName = host: lib.replaceStrings [":" "*"] ["_" "any"] host;
      promptedRegistries = builtins.attrNames (lib.filterAttrs (_: c: c.auth.passwordPrompt) settings.registries.configs);
      registryPasswords = lib.mapAttrs (
        host: c:
          if c.auth.passwordPrompt
          then config.clan.core.vars.generators."kube-registries-${instanceName}".files."${registryFileName host}-password".path
          else c.auth.passwordFile
      ) (lib.filterAttrs (_: c: c.auth.passwordPrompt || c.auth.passwordFile != null) settings.registries.configs);

      # The machine's typed taints (`nodeTaints`), `key[=value]:Effect`
      nodeTaintConfig = lib.optionalAttrs (machineSettings.nodeTaints != []) {
        node-taint =
          map (
            taint: "${taint.key}${lib.optionalString (taint.value != null) "=${taint.value}"}:${taint.effect}"
          )
          machineSettings.nodeTaints;
      };

      # The keys the service renders. The distro adds its own (CNI off,
      # kube-proxy off, the helm controller and the cloud controller).
      ownedServerConfig =
        {
          token-file = serverTokenPath;
          agent-token-file = agentTokenPath;
          tls-san =
            [
              kubeapiAddr
            ]
            ++ lib.unique (
              lib.filter (address: address != null) (lib.concatMap (
                  m: let
                    addr = memberAddr m.machineName;
                  in [
                    addr.ipv4
                    addr.ipv6
                  ]
                )
                roleMembers)
            );
          cluster-cidr = resolvedCidrs.clusterCidr;
          service-cidr = resolvedCidrs.serviceCidr;
          disable-kube-proxy = true;
          node-label = computedNodeLabels;
          # D97 (tier A): etcd's metrics on loopback and the node's fabric
          # addresses, never the wildcard. The node firewall opens 2381
          # to a scraper's row only.
          # On the tailnet the run-time drop-in names them.
          ${
            if onTailnet
            then null
            else "etcd-arg"
          } = [
            "listen-metrics-urls=${lib.concatStringsSep "," (
              ["http://127.0.0.1:2381"]
              ++ lib.optional (nodeIPv4 != null) "http://${nodeIPv4}:2381"
              ++ lib.optional (nodeIPv6 != null) "http://[${nodeIPv6}]:2381"
            )}"
          ];
        }
        // nodeTaintConfig
        # D148: the nodes of an `hcloud` site write their own pod
        # blocks. Kubernetes' allocator would give each Node a block of
        # the cluster's ranges first, and a Node's blocks are written
        # once.
        // lib.optionalAttrs nodeWritesBlocks {
          kube-controller-manager-arg = ["allocate-node-cidrs=false"];
        }
        # specs/topolvm.md §4.2: the gate, or the file that names the
        # TopoLVM extender
        // lib.optionalAttrs (topolvmSchedulerArgs != []) {
          kube-scheduler-arg = topolvmSchedulerArgs;
        }
        // lib.optionalAttrs (isInit && distro.clusterInitKey) {
          cluster-init = true;
        }
        // lib.optionalAttrs (!isInit) {
          server = joinUrl;
        }
        // distro.serverConfig {
          inherit settings resolvedCidrs kubeapiPort podSecurityFile nodeIPv4 nodeIPv6;
          audit = lib.optionalAttrs settings.audit.enable {
            policyFile = auditPolicyFile;
            logPath = auditLogPath;
          };
        };

      ownedAgentConfig =
        {
          server = joinUrl;
          token-file = agentTokenPath;
          node-label = computedNodeLabels;
          # DP-K18: the node is named like the machine. An elastic one has
          # its name from its provider: the host's, the distro's default
          ${
            if isElastic
            then null
            else "node-name"
          } =
            machine.name;
        }
        // nodeTaintConfig
        // distro.agentConfig {inherit settings nodeIPv4 nodeIPv6;};

      baseServerConfig =
        ownedServerConfig
        // {
          disable = disabledAddons;
          # DP-K18: the node is named like the machine
          node-name = machine.name;
        }
        # the service's API server flags first, then the operator's
        # allowlisted ones (`apiServer.args`)
        // lib.optionalAttrs (ownedServerConfig ? kube-apiserver-arg || apiUsers != [] || settings.apiServer.args != {}) {
          kube-apiserver-arg =
            (ownedServerConfig.kube-apiserver-arg or [])
            ++ lib.optional (apiUsers != []) "token-auth-file=${kube.ingress.tokenFile name}"
            ++ flagArgs settings.apiServer.args;
        }
        // kubeletArgConfig ownedServerConfig;

      baseAgentConfig = ownedAgentConfig // kubeletArgConfig ownedAgentConfig;

      cleanConfig = lib.filterAttrs (_: v: v != null) (
        {
          resolv-conf =
            if config.services.resolved.enable
            then "/run/systemd/resolve/resolv.conf"
            else "/etc/resolv.conf";
        }
        // (
          if isServer
          then baseServerConfig
          else baseAgentConfig
        )
      );
      configPath = pkgs.writeText "${name}-config.yaml" (builtins.toJSON cleanConfig);

      # What the distro's own pieces (distro.nixos, distro.pki) read.
      ctx = {
        inherit
          lib
          kube
          config
          pkgs
          instanceName
          settings
          role
          isServer
          isInit
          joinUrl
          serverTokenPath
          agentTokenPath
          nodeIPv4
          nodeIPv6
          computedNodeLabels
          effectivePackage
          effectiveImages
          configPath
          dataDir
          ;
        adminKubeconfigPath =
          config.clan.core.vars.generators."kube-admin-kubeconfig-${instanceName}".files."kubeconfig.yaml".path;
        pkiGenerator = config.clan.core.vars.generators."kube-pki-${instanceName}";
      };
    in {
      imports = [
        ../../lib/kube-cluster/network-facts.nix
        # the ownership registry: this service declares what it owns
        ../../lib/ownership.nix
        ../../lib/modes.nix
        # the forward table, the source filter and the guard verifier
        ../../lib/guards
        ../../lib/tailnet-peers
        ../../lib/public-entry/nixos.nix
        ../../lib/elastic/nixos.nix
      ];

      # D19: the ONE host routing stack (FRR) is owned by
      # routed-fabric — the distro service renders no BIRD and no
      # second FRR stack; it publishes the kube_cluster facts
      # routed-fabric consumes.

      # Internal eval seam for tests (rendered distro config.yaml and
      # the bundle's object JSON; bundleJson only on the clusterInit
      # node).
      options.clan.kubeClusters = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              renderedDistroConfig = lib.mkOption {
                type = lib.types.attrs;
                internal = true;
              };
              bundleJson = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                internal = true;
                default = null;
              };
              # D151: this node's host policy as the agent loads it;
              # null on a fabric and with `firewall.hostPolicy = "off"`
              hostPolicy = lib.mkOption {
                type = lib.types.nullOr lib.types.attrs;
                internal = true;
                default = null;
              };
              # Per-machine seam of cilium.version: the release whose
              # images this machine preloads and, on the clusterInit
              # server, whose manifest it applies. Set from the instance
              # setting; a specialisation may override it to stage an
              # upgrade on one machine.
              ciliumVersion = lib.mkOption {
                type = lib.types.enum ciliumLib.versions;
                internal = true;
              };
            };
          }
        );
        internal = true;
        default = {};
      };

      config = lib.mkMerge [
        # Outside the mode scope: the seam always has a value.
        {clan.kubeClusters.${instanceName}.ciliumVersion = lib.mkDefault settings.cilium.version;}
        (modeScope.scope modeActive {
          nixpkgs.overlays = lib.mkAfter [inputs.org-pkgs.overlays.kubernetes];

          clan = {
            _networkFacts = {
              forwarding = true;
              # The cluster's ranges, for the overlap checks of
              # lib/ownership.nix (containers, the tailnet).
              clusters.${instanceName} = {
                distro = name;
                ciliumId = resolvedCiliumId;
                inherit
                  (resolvedCidrs)
                  podCIDRv4
                  podCIDRv6
                  serviceCIDRv4
                  serviceCIDRv6
                  ;
              };
            };
            kubeClusters.${instanceName} = {
              renderedDistroConfig = cleanConfig;
              bundleJson = lib.mkIf isInit bundle.json;
              hostPolicy = lib.mkIf (hostPolicyMode != "off") hostPolicy;
            };
          };

          assertions =
            modeScope.assertions {
              service = name;
              inherit instanceName config;
              machineName = machine.name;
              inherit (machineSettings) modes;
              everyMode =
                if isServer && builtins.length (builtins.attrNames allMembers) > 1
                then "an etcd voter of a cluster with other machines"
                else null;
            }
            # R10 (owner, 2026-12-08): a Kubernetes minor a pinned
            # component does not list (Cilium's support matrix) is
            # refused; pin a listed one
            ++ [
              {
                assertion = lib.elem packageMinor k8sVersions.supportedMinors;
                message = "${name}/${instanceName}: Kubernetes ${packageMinor} (${effectivePackage.name}) is not in the support matrix of every pinned component (supported: ${lib.concatStringsSep ", " k8sVersions.supportedMinors}; ${
                  lib.concatStringsSep "; " (lib.mapAttrsToList (component: minors: "${component}: ${lib.concatStringsSep ", " minors}") k8sVersions.componentSupport)
                }). Set packages.${name} to a supported minor, e.g. pkgs.${name}_${lib.replaceStrings ["."] ["_"] k8sVersions.defaultMinor} (D34)";
              }
            ]
            # DP-E1, R27: the fleet checks hold for every consumer, also
            # one that never imported `fleetChecksModule`: each kube
            # machine evaluates them as its own assertions
            ++ builtins.attrValues (kube.mkFleetChecks clanLib exports)
            # netkit pod devices need kernel 6.7, BBR for pods 5.18
            ++ [
              {
                assertion = lib.all (c: !(c.auth.passwordPrompt && c.auth.passwordFile != null)) (lib.attrValues settings.registries.configs);
                message = "${name}/${instanceName}: registries.configs.<host>.auth: set passwordPrompt or passwordFile, not both";
              }
              {
                assertion = lib.all (c: (c.auth.passwordPrompt || c.auth.passwordFile != null) -> c.auth.username != null) (lib.attrValues settings.registries.configs);
                message = "${name}/${instanceName}: registries.configs.<host>.auth: a password needs a username";
              }
            ]
            ++ [
              {
                assertion = ciliumStatic.bpf.datapathMode == "veth" || lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.7";
                message = "${name}/${instanceName}: Cilium's datapath mode '${ciliumStatic.bpf.datapathMode}' needs Linux 6.7 or newer; this machine runs ${config.boot.kernelPackages.kernel.version}. Use a newer boot.kernelPackages";
              }
              {
                assertion = !ciliumStatic.bandwidthManager.bbr || lib.versionAtLeast config.boot.kernelPackages.kernel.version "5.18";
                message = "${name}/${instanceName}: BBR for pods needs Linux 5.18 or newer; this machine runs ${config.boot.kernelPackages.kernel.version}";
              }
            ]
            # specs/host-services.md §1 rule 1, §7.1
            ++ map (message: {
              assertion = false;
              message = "${name}/${instanceName}: host services: ${message}";
            }) (hostServices.withoutFabric ++ hostServices.duplicates)
            ++ map (message: {
              assertion = false;
              message = "${name}/${instanceName}: Cilium devices: ${message}";
            }) (
              kube.devices.vpnViolations {
                inherit clanLib exports members;
                # on the tailnet its link is the transport; any other VPN
                # link stays refused
                devices = lib.subtractLists (lib.optionals onTailnet transportInterfaces) (lib.splitString " " (ciliumProfile.devices or ""));
              }
              ++ kube.devices.routerViolations {
                inherit clanLib exports members;
                devices = lib.splitString " " (ciliumProfile.devices or "");
              }
              ++ kube.devices.edgeViolations {
                inherit clanLib exports members;
                devices = lib.splitString " " (ciliumProfile.devices or "");
                transportLinks = lib.mapAttrs (_: facts: facts.interfaces) (lib.filterAttrs (_: facts: facts != null) allTransportFacts);
              }
              ++ kube.devices.underlayViolations {
                inherit clanLib exports members;
                insideRanges = siteInsideRanges;
                nativeRoutingCidrs = [
                  settings.network.nativeRoutingCIDRv4
                  settings.network.nativeRoutingCIDRv6
                ];
              }
            )
            # specs/site.md §7, "Not both transports"
            ++ [
              {
                assertion = lib.count (transport: transport != null) [settings.network.site settings.network.fabric settings.network.tailnet] == 1;
                message = "${name}/${instanceName}: a cluster names a site, a fabric or a tailnet, exactly one (specs/site.md §7): network.site is ${builtins.toJSON settings.network.site}, network.fabric is ${builtins.toJSON settings.network.fabric}, network.tailnet is ${builtins.toJSON settings.network.tailnet}";
              }
            ]
            ++ [
              {
                assertion = onTailnet || !settings.privatePool.enable;
                message = "${name}/${instanceName}: privatePool needs network.tailnet: its addresses are routes of the tailnet (D302)";
              }
              {
                assertion = onTailnet || settings.network.people == [];
                message = "${name}/${instanceName}: network.people needs network.tailnet: people come over the tailnet";
              }
              {
                assertion = !onTailnet || unknownPeople == [];
                message = "${name}/${instanceName}: network.people names ${lib.concatStringsSep ", " unknownPeople}, no group of `people` of the server of ${toString settings.network.tailnet}";
              }
              {
                assertion = !(lib.elem "admin" settings.developers);
                message = "${name}/${instanceName}: `developers` has the name 'admin', which the admin kubeconfig has";
              }
              {
                assertion = !onTailnet || distro.tailnet or false;
                message = "${name}/${instanceName}: network.tailnet is not built for ${distro.displayName} yet (specs/tailnet-services.md §11, step 9); use k3s";
              }
              # Cilium hides a pod behind its node only on a `devices` link:
              # by an unknown uplink its packets leave with the pod's
              # address, and no answer comes back
              {
                assertion =
                  !onTailnet
                  || kube.devices.uplinks {
                    inherit clanLib exports;
                    machineName = machine.name;
                  }
                  != []
                  # an entry names its uplink itself
                  || lib.elem machine.name entryMembers;
                message = "${name}/${instanceName}: the uplink of '${machine.name}' is not known, so its pods would reach nothing outside the cluster: declare the link of its default route with the service netif (a gateway, DHCP or router advertisements)";
              }
            ]
            # D166: the mesh group is a site cluster's; a fabric is its
            # own group (D54)
            ++ [
              {
                assertion = settings.mesh.group == null || settings.network.site != null;
                message = "${name}/${instanceName}: mesh.group '${toString settings.mesh.group}' is set on a cluster of a fabric: there the mesh group is the fabric itself (network.fabric, D54). Only a cluster on a site names its group (specs/site.md §5, D166)";
              }
            ]
            # specs/site.md §4.2, §7: the blocks the nodes of an `hcloud`
            # site write themselves
            ++ lib.optionals nodeWritesBlocks (
              lib.mapAttrsToList (member: blocks: {
                assertion = blocks.fits;
                message = "${name}/${instanceName}: member '${member}' (address ${toString allTransportFacts.${member}.ipv4}) takes block number ${toString blocks.number} of the IPv4 pod range ${toString resolvedCidrs.podCIDRv4}, and the range does not hold it: a node's block is the /24 numbered by the host part of its address (specs/site.md §4.2, D170). Use a pod range of a /16, or a node address with a smaller host part";
              })
              podBlocks
              ++ [
                (let
                  byBlock = lib.groupBy (member: podBlocks.${member}.ipv4) (builtins.attrNames podBlocks);
                  shared = lib.filterAttrs (_: names: builtins.length names > 1) byBlock;
                in {
                  assertion = shared == {};
                  message = "${name}/${instanceName}: two members compute one IPv4 pod block: ${
                    lib.concatStringsSep "; " (lib.mapAttrsToList (block: names: "${block} for ${lib.concatStringsSep ", " names}") shared)
                  }. A node's block is numbered by the host part of its address in a node subnet of a /24 at most (specs/site.md §4.2)";
                })
                (let
                  v4Inside = builtins.filter (range: !(lib.hasInfix ":" range)) siteInsideRanges;
                  outside = builtins.filter (range: !(kube.podBlocks.contains range resolvedCidrs.podCIDRv4)) v4Inside;
                in {
                  # the provider drops a source outside its network, and
                  # the route a server gets for the network must cover
                  # the pods (specs/native-sites.md §10.2)
                  assertion = outside == [];
                  message = "${name}/${instanceName}: the IPv4 pod range ${toString resolvedCidrs.podCIDRv4} lies outside the site's network (${lib.concatStringsSep ", " outside}): the provider routes and checks sources inside `network4` only. Set network.podCIDRv4 inside it, or widen the site's network4";
                })
              ]
            )
            ++ (kube.assertions.mkClusterAssertions {
              inherit
                instanceName
                roleMembers
                settings
                resolvedCidrs
                ;
              transportFacts = allTransportFacts;
              # K-A8: the distro's own options (rke2 `profile`)
              extraClusterLevel = builtins.attrNames (distro.extraOptions lib) ++ ["apiServer"];
              # Cross-role parity (the export is per-member; fleet
              # consumers read one scope — all roles must agree on the
              # cluster-level knobs). Sourced from MACHINE-level
              # settings (roles.<r>.settings is deprecated read-side in
              # clan-core) — per-machine overrides are covered too.
              roleSettings = lib.flatten (
                lib.mapAttrsToList (
                  roleName: r:
                    lib.mapAttrsToList (machineName: m: {
                      name = "${roleName}/${machineName}";
                      inherit (m) settings;
                    }) (r.machines or {})
                )
                roles
              );
            })
            ++ (kube.topolvm.assertions {
              prefix = "${name}/${instanceName}";
              inherit settings roleMembers;
              support = topolvmSupport;
              minor = packageMinor;
              minorSupported = k8sVersions.supports "topolvm" packageMinor;
            })
            ++ (kube.assertions.mkPoolAssertions {
              inherit instanceName;
              inherit settings;
              members = poolMembers;
              ciliumId = resolvedCiliumId;
              reservedCidrs = [
                resolvedCidrs.podCIDRv4
                resolvedCidrs.podCIDRv6
                resolvedCidrs.serviceCIDRv4
                resolvedCidrs.serviceCIDRv6
              ];
              # DP-K21: what the members hold themselves: their node
              # addresses and every static address of their netif links
              nodeAddresses = let
                host = address: let
                  plain = builtins.head (lib.splitString "/" address);
                in "${plain}/${
                  if lib.hasInfix ":" plain
                  then "128"
                  else "32"
                }";
              in
                lib.unique (
                  lib.concatMap (
                    m: let
                      addr = memberAddr m.machineName;
                    in
                      map host (lib.filter (a: a != null) [addr.ipv4 addr.ipv6])
                      ++ lib.concatMap (
                        value: lib.concatMap (link: map host (link.addresses or [])) (builtins.attrValues (value.netif.links or {}))
                      ) (builtins.attrValues (clanLib.selectExports (scope: scope.serviceName == "netif" && scope.machineName == m.machineName) exports))
                  )
                  roleMembers
                );
            })
            # D9: a fabric-allocated node ASN equal to the cluster's Cilium
            # ASN makes the Cilium→FRR `::1` session accidental iBGP.
            ++ (kube.assertions.mkBgpAsnAssertions {
              inherit instanceName hostAsns;
              ciliumAsn = dp.asns.cilium;
              fabric = toString settings.network.fabric;
            });

          warnings = kube.assertions.mkClusterWarnings {inherit instanceName roleMembers;};

          # K1: a machine gets only the secrets its role reads. An agent
          # joins with the agent token; the server token is a server's.
          clan.core.vars.generators = lib.mkMerge (
            # the image of an elastic worker holds no secret
            lib.optionals (!isElastic) [
              (kube.vars.mkAgentTokenGenerator {inherit pkgs instanceName;})
              (kube.vars.mkHaproxyGenerator {inherit pkgs instanceName;})
            ]
            # K1: an instance's token on the servers, which check it
            ++ lib.optionals isServer (map (i:
                kube.ingress.identity.generator {
                  inherit pkgs;
                  instance = i.name;
                })
              ingresses
              ++ map (r:
                kube.ingress.identity.logsGenerator {
                  inherit pkgs;
                  instance = r.name;
                })
              logReaders)
            # specs/ingress.md §6.5: read by the init server's oneshot only
            ++ lib.optionals isInit (kube.ingress.secrets.generators ingresses)
            # D60: the mesh group CA (shared across the group) and the
            # per-cluster apiserver leaf set (SANs = the published
            # endpoints), on the clusterInit server only: its secrets
            # oneshot is the one reader. share = true keeps one
            # generation per group/instance.
            ++ lib.optionals isInit [
              (kube.vars.mkMeshCaGenerator {
                inherit pkgs;
                group = meshGroup;
              })
              (kube.vars.mkMeshCertGenerator {
                inherit pkgs instanceName;
                group = meshGroup;
                sans = meshSans;
              })
              # D96: the Hubble CA of the mesh group and the cluster's
              # Hubble leaves, read by the Hubble secrets unit
              (kube.vars.mkHubbleCaGenerator {
                inherit pkgs;
                group = meshGroup;
              })
              (kube.vars.mkHubbleCertGenerator {
                inherit pkgs instanceName;
                group = meshGroup;
              })
            ]
            # specs/topolvm.md §4.2: the pod webhook's CA and serving
            # certificate (scoring `extender`), read by its secrets unit
            ++ lib.optional (isInit && topolvmExtender) (kube.vars.mkTopolvmWebhookGenerator {
              inherit pkgs instanceName;
              inherit (topolvmLib.webhook) dnsNames;
            })
            ++ lib.optionals isServer [
              (kube.vars.mkServerTokenGenerator {inherit pkgs instanceName;})
              (kube.vars.mkAdminKubeconfigGenerator {
                inherit pkgs instanceName;
                server = "https://${kubeapiAddr}:${toString haproxyKubeapiPort}";
              })
            ]
            ++ lib.optionals isServer (map (developer:
                kube.vars.mkDeveloperKubeconfigGenerator {
                  inherit pkgs instanceName developer;
                  server = "https://${kubeapiAddr}:${toString haproxyKubeapiPort}";
                })
              settings.developers)
            # the custom CA tree: on every server (rke2) or the init
            # server only (k3s), whichever machines distro.pki reads it on
            ++ lib.optional (
              if distro.pkiGeneratorOn == "server"
              then isServer
              else isInit
            ) (kube.vars.mkPkiGenerator {inherit pkgs instanceName;})
            # a monitoring server's certificate comes from that CA (D290)
            ++ lib.optionals isInit (map (scraper:
              kube.vars.mkMetricsCertGenerator {
                inherit pkgs;
                inherit (scraper) instanceName;
                cluster = instanceName;
              }) (lib.filter (scraper: scraper.kubeMetrics) hostServices.scrapers))
            # registry passwords asked by `clan vars generate`, never in
            # the store (`registries.configs.<host>.auth.passwordPrompt`)
            ++ lib.optional (promptedRegistries != []) {
              "kube-registries-${instanceName}" = {
                share = true;
                prompts = lib.listToAttrs (map (host: {
                    name = "${registryFileName host}-password";
                    value = {
                      description = "The ${host} registry password of cluster ${instanceName}";
                      type = "hidden";
                      persist = true;
                    };
                  })
                  promptedRegistries);
              };
            }
          );

          # DP-K27: tailscaled sets src_valid_mark for a strict rp_filter,
          # which no kube node has, and breaks Cilium's L7 rules on IPv4
          systemd.services.tailscaled.environment = lib.mkIf onTailnet {TS_DEBUG_DISABLE_SRC_VALID_MARK = "true";};

          boot = {
            kernelModules = [
              "br_netfilter"
              "overlay"
            ];
            kernel.sysctl = {
              "net.ipv4.conf.all.rp_filter" = lib.mkForce 2;
              # DP-K27: with it the kernel looks a packet's source up
              # under the packet's mark. Cilium's proxy mark leads to a
              # local route there, so every IPv4 packet an L7 rule
              # redirects is dropped
              "net.ipv4.conf.all.src_valid_mark" = lib.mkForce 0;
              "net.ipv4.ip_forward" = lib.mkForce true;
              "net.ipv6.conf.all.forwarding" = lib.mkForce true;
            };
          };

          # D78: the Pod Security default and the audit policy, on the
          # servers (the API server reads them)
          environment.etc = lib.mkIf isServer (
            {
              "rancher/${name}/pod-security.yaml" = {
                text = podSecurityConfig;
                mode = "0644";
              };
            }
            // lib.optionalAttrs settings.audit.enable {
              "rancher/${name}/audit-policy.yaml" = {
                text = auditPolicy;
                mode = "0644";
              };
            }
          );

          fileSystems."/sys/fs/bpf" = {
            device = "bpffs";
            fsType = "bpf";
            options = [
              "rw"
              "nosuid"
              "nodev"
              "noexec"
              "relatime"
              "mode=700"
            ];
          };

          # Cilium's bandwidth manager owns the root qdisc (fq) of every
          # `devices` link; an IfState reapply leaves it (N6). A name
          # ending in `+` is Cilium's prefix form.
          clanServices.networking.owners.cilium.qdiscs = map (device:
            if lib.hasSuffix "+" device
            then "^${lib.escapeRegex (lib.removeSuffix "+" device)}"
            else "^${lib.escapeRegex device}$") (lib.filter (device: device != "") (lib.splitString " " (ciliumProfile.devices or "")));

          # The shared guards (lib/guards). The forward table: pods and
          # the fabric, and pods out by an outside link; every other
          # pair is refused (DP-K9), so a node never routes between two
          # outside links. On a Cilium node with BPF host routing pod
          # traffic does not pass the forward hook at all; the pairs are
          # for the nodes and paths where it does. The source filter:
          # first on every Cilium device that is no fabric link, so no
          # outside sender is taken for a member, a pod or a fabric
          # origin (DP-S1). The kube guard table is verified (DP-H3).
          clanServices.publicEntry = lib.mkIf servesPublic {
            name = instanceName;
            node = true;
            pools = publicBlocks;
            podRanges = [resolvedCidrs.podCIDRv4 resolvedCidrs.podCIDRv6];
            entryTag = publicEntry.tag instanceName;
            ciliumAsn = dp.bgpBundle.asns.cilium;
            tailnetMtu = ownTransport.linkMtu;
          };

          clanServices.guards = {
            enable = true;
            tables = ["inet kube-${instanceName}"] ++ lib.optional onTailnet "inet ${kube.tailnet.tableName instanceName}";
            forward = {
              groups = {
                pods = ["cilium*" "lxc*"];
                fabric = transportInterfaces;
                outside = outsideDevices;
              };
              allow = [
                {
                  from = "pods";
                  to = "pods";
                }
                {
                  from = "pods";
                  to = "fabric";
                }
                {
                  from = "fabric";
                  to = "pods";
                }
                {
                  from = "pods";
                  to = "outside";
                }
              ];
            };
            sourceFilter = {
              links = outsideDevices ++ siteFilter.links;
              deny = insideSources ++ siteFilter.deny;
              inherit (siteFilter) allow;
              # DP-K1, DP-F21: the Service CIDRs take only the `admin`
              # leaves, judged ahead of Cilium on every Cilium link: on
              # the fabric links (inside: no source deny there) and the
              # outside ones
              guard = {
                links = transportInterfaces;
                destinations = lib.filter (c: c != null) [
                  resolvedCidrs.serviceCIDRv4
                  resolvedCidrs.serviceCIDRv6
                ];
                sources = adminSources;
              };
            };
          };

          networking = {
            nftables = {
              enable = true;
              # L1 (specs/kube.md): the cluster's pods and
              # Services are reached over the fabric's links, the pod
              # links, or a link whose owner declared it inside
              # (`clan.networkFacts.fabricInside`: a router zone with
              # `fabric = true`). A host on any other
              # link (the underlay LAN) that routes a pod or Service
              # address to this node is dropped and counted. Limit: a
              # packet that a Cilium device hands straight to a local pod
              # never enters netfilter; the clusterwide policy (kube
              # step 7) guards that path. Every member has fabric links
              # (D76), so the table is always rendered.
              tables."kube-${instanceName}" = {
                family = "inet";
                content = let
                  inside = lib.unique (transportInterfaces ++ ["lo" "cilium*" "lxc*"] ++ config.clan.networkFacts.fabricInside);
                  names = lib.concatMapStringsSep ", " (name: ''"${name}"'') inside;
                  # D302: an outside host never routes into the private pool
                  ofPrivate = v6: builtins.filter (cidr: lib.hasInfix ":" cidr == v6) (lib.optionals (privateBlocks != null) privateBlocks);
                  set = cidrs: "{ ${lib.concatStringsSep ", " (lib.filter (cidr: cidr != null) cidrs)} }";
                in ''
                  chain ingress {
                    type filter hook prerouting priority raw; policy accept;
                    iifname { ${names} } accept
                    ip daddr ${set ([resolvedCidrs.podCIDRv4 resolvedCidrs.serviceCIDRv4] ++ ofPrivate false)} counter drop comment "outside to the cluster's pods and Services"
                    ip6 daddr ${set ([resolvedCidrs.podCIDRv6 resolvedCidrs.serviceCIDRv6] ++ ofPrivate true)} counter drop comment "outside to the cluster's pods and Services"
                  }
                '';
              };
            };
            firewall = {
              checkReversePath = "loose";
              # DP-K27: a packet Cilium's L7 proxy rules redirected
              # (TPROXY: mark 0x200 under 0xf00, a transparent socket)
              # routes to `lo` by table 2004: the fib check finds no
              # output link for its source. Exempt exactly that packet:
              # a mark alone a pod cannot forge (Cilium overwrites it),
              # and the transparent socket only Envoy and the DNS proxy
              # hold. No link limit: a remote client's redirect arrives
              # on a fabric link.
              extraReversePathFilterRules = lib.concatStringsSep "\n" (
                map (iface: ''iifname "${iface}" accept'') transportInterfaces
                ++ [ciliumProxyRule]
              );
              # D76 (specs/kube.md): neither the fabric links
              # (routed-fabric has no option to trust one, D75) nor
              # Cilium's host links are trusted. The cluster opens its own
              # ports only, by source, from one matrix
              # (lib/kube-cluster/firewall.nix). A pod's API traffic
              # (ClusterIP translated to a server's 6443) arrives with its
              # pod source. The HAProxy fronts bind loopback: no row.
              extraInputRules =
                # DP-K27: the same redirected packet reaches the proxy's
                # socket through the input hook with the pod's
                # destination port; without this rule the drop policy
                # stops every connection an L7 rule selects.
                ciliumProxyRule
                + "\n"
                + kube.render.renderFirewallMatrix {
                  guardInterfaces = transportInterfaces;
                  guardInterfacesByFamily = matrixLinks;
                  rows = firewallRows;
                  sources = firewallSources;
                };
              extraForwardRules = ''
                iifname { "cilium*", "lxc*" } accept
                oifname { "cilium*", "lxc*" } accept
              '';
            };
            # kubeapi FQDN -> loopback: every node talks to its LOCAL
            # haproxy (the per-node kube-apiserver load balancer, fronts
            # on loopback only), which balances across the servers' node
            # addresses with TLS /readyz healthchecks.
            extraHosts = ''
              127.0.0.1 ${kubeapiAddr}
              ::1 ${kubeapiAddr}
            '';
          };

          # --- haproxy: per-node kube-apiserver load balancer --------
          # Servers run kube-apiserver/supervisor, but every node needs
          # the LB path: an agent's join and its API traffic ride ITS
          # OWN haproxy.
          services.haproxy = {
            enable = true;
            config = haproxyConfig;
          };

          # The fronts bind loopback, which always exists: haproxy needs
          # no network unit to start (T3), and `after` orders without
          # requiring. Every server line leaves from this node's fabric
          # address (`source`), which IfState creates on the fabric
          # loopback (specs/data-plane-contract.md), so ordering after it
          # makes the first health checks find it. Until the fabric
          # carries the address a backend is DOWN, then UP, with no
          # restart.
          systemd.services.haproxy = {
            after = ["ifstate.service"];
            unitConfig.StartLimitIntervalSec = 0;
          };
        })

        # The distro's runtime: services.<distro>, its config.yaml in
        # /etc and its tmpfiles (services/<distro>).
        (modeScope.scope modeActive (distro.nixos ctx))

        # The custom CA tree reaches the distro before its server
        # starts, so it adopts the clan CAs (distro.pki).
        (lib.mkIf modeActive (distro.pki ctx))

        # The tokens of the `ingress` instances (specs/ingress.md §6.3)
        (lib.mkIf (modeActive && isServer && apiUsers != []) (kube.ingress.mkTokenUnit {
          inherit pkgs;
          distroName = name;
          inherit (distro) serverUnit;
          users = let
            inherit (kube.ingress) identity;
            path = generator: config.clan.core.vars.generators.${generator}.files.token.path;
          in
            map (i: {
              user = identity.user i.name;
              inherit (identity) group;
              path = path (identity.generatorName i.name);
            })
            ingresses
            ++ map (r: {
              user = identity.logsUser r.name;
              group = identity.logsGroup;
              path = path (identity.logsGeneratorName r.name);
            })
            logReaders;
        }))

        # Their Secrets from clan vars (specs/ingress.md §6.5)
        (lib.mkIf (modeActive && isInit && ingresses != []) (kube.ingress.secrets.mkUnit {
          inherit pkgs instanceName kubeconfigPath;
          namePrefix = name;
          inherit (distro) serverUnit;
          bootstrapUnit = "${name}-${instanceName}-bootstrap-apply.service";
          instances = ingresses;
          pathOf = generator: file: config.clan.core.vars.generators.${generator}.files.${file}.path;
        }))

        # The state beacon on every member (D78)
        (lib.mkIf modeActive (
          kube.nixos.mkStateBeacon {
            inherit pkgs dataDir;
            namePrefix = "${name}-${instanceName}";
            addresses = lib.filter (a: a != null) [
              nodeIPv4
              nodeIPv6
            ];
            port = beaconPort;
          }
        ))

        # The started mark (D78, R8): every server, so any server can be
        # made the clusterInit server later.
        (lib.mkIf (modeActive && isServer) (
          kube.nixos.mkStartedMark {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            inherit (distro) serverUnit;
            etcdDir = "${dataDir}/server/db/etcd";
            startedMark = "${dataDir}/server/started-${instanceName}";
          }
        ))

        # The init decider (D78): the clusterInit server founds a cluster
        # only when every other member says it remembers none; a wiped
        # init server rejoins through a drop-in.
        (lib.mkIf (modeActive && isInit) (
          kube.nixos.mkInitGuard {
            inherit pkgs beaconPort joinUrl;
            namePrefix = "${name}-${instanceName}";
            beforeUnit = distro.serverUnit;
            etcdDir = "${dataDir}/server/db/etcd";
            foundMark = "${dataDir}/server/allow-new-cluster-${instanceName}";
            rejoinMark = "${dataDir}/server/rejoin-${instanceName}";
            startedMark = "${dataDir}/server/started-${instanceName}";
            rejoinDropin = "/etc/rancher/${name}/config.yaml.d/90-rejoin-${instanceName}.yaml";
            inherit (distro) clusterInitKey;
            peersFile =
              if onTailnet
              then "/run/tailnet-peers/${name}-${instanceName}-members.json"
              else null;
            peers = lib.optionals (!onTailnet) (map (
              m: let
                addr = memberAddr m.machineName;
              in
                if addr.ipv4 != null
                then addr.ipv4
                else addr.ipv6
            ) (builtins.filter (m: m.machineName != machine.name) roleMembers));
          }
        ))

        # Its addresses, API servers and guard, found at run time
        (lib.mkIf (modeActive && onTailnet) (
          kube.tailnet.mkNode {
            inherit config pkgs instanceName isServer podSources dataDir privateBlocks;
            nodeName = nodeNameInShell;
            distroName = name;
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
            rows = firewallRows;
            haproxyTemplate = haproxyConfig;
            ports =
              {api = kubeapiPort;}
              // lib.optionalAttrs distro.supervisor {supervisor = supervisorPort;};
            tags = tailnetTags;
            readerTags = lib.optionals isServer readerTags;
            people = lib.optionals isServer people;
            scraperTags = lib.unique (map (scraper: scraper.tag) (builtins.filter (scraper: scraper.tag != null) hostServices.scrapers));
          }
        ))

        # T4 (D78): a changed server token var is refused at the next
        # start of a server that has data, with the runbook line
        (lib.mkIf (modeActive && isServer) (
          kube.nixos.mkTokenStamp {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            inherit (distro) serverUnit;
            distroName = name;
            etcdDir = "${dataDir}/server/db/etcd";
            tokenFile = serverTokenPath;
            stampFile = "${dataDir}/server/token-stamp-${instanceName}";
          }
        ))

        # D148: a node of an `hcloud` site writes its own pod blocks
        (lib.mkIf (modeActive && podBlocks ? ${machine.name}) (
          kube.nixos.mkPodBlocks {
            inherit pkgs dataDir;
            namePrefix = "${name}-${instanceName}";
            nodeName = nodeNameInShell;
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
            blocks = let
              own =
                podBlocks.${
                  machine.name
                } or {
                  ipv4 = "";
                  ipv6 = "";
                };
            in [own.ipv4 own.ipv6];
          }
        ))

        # Its name, its join key and its token come from the provider
        (lib.mkIf isElastic {
          clanServices.elastic = {
            cluster = instanceName;
            # tailscaled tells Headscale the name it starts with: a second
            # boot logs in by itself, before the unit that asks for it
            before = ["tailscaled.service" "tailscaled-autoconnect.service" "haproxy.service" distro.agentUnit];
          };
          assertions = [
            {
              assertion = onTailnet && config.services.tailscale.authKeyFile == elastic.files.authKey;
              message = "${name}/${instanceName}: '${machine.name}' is an elastic worker: give it the role `client` of the cluster's `headscale` instance with `elastic = true`";
            }
          ];
        })

        # What the machines of the role `elastic` are given at boot, and
        # what is left of them when they are gone
        (lib.mkIf (modeActive && isServer && elasticMembers != {}) (
          kube.elastic.mkServer {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = "${name}-${instanceName}";
            nodeName = machine.name;
            inherit (distro) serverUnit;
            distroPackage = effectivePackage;
            distroName = name;
            nodeTimeout = settings.elastic.nodeTimeout;
            caCrt = haproxyHealthcheckFiles."kubeapi-ca.crt".path;
            clientPem = haproxyHealthcheckFiles."kubeapi-client.pem".path;
          }
        ))

        # A planned reboot moves the pods away first (probe Z)
        (lib.mkIf modeActive (
          kube.nixos.mkDrain {
            inherit pkgs dataDir kubeconfigPath isServer;
            evictFor =
              if isElastic
              then machineSettings.elastic.drainTimeout
              else null;
            namePrefix = "${name}-${instanceName}";
            nodeName = nodeNameInShell;
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
          }
        ))

        # D282: a worker whose Node is gone joins again
        (lib.mkIf (modeActive && !isServer) (
          kube.nixos.mkRejoin {
            inherit pkgs dataDir;
            namePrefix = "${name}-${instanceName}";
            nodeName = nodeNameInShell;
            runtimeUnit = distro.agentUnit;
            apiUrl = "https://${kubeapiAddr}:${toString haproxyKubeapiPort}";
          }
        ))

        # DP-K1, DP-K10: the guard policies as files, on every node
        (lib.mkIf modeActive (
          kube.nixos.mkStaticPolicies {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            directory = ciliumLib.staticPolicyPath;
            policies =
              map (policy: {
                inherit (policy) name;
                object = kube.render.guardPolicyObject policy;
              })
              guardPolicies
              # D151: this node's host policy, from its own matrix
              ++ lib.optional (hostPolicyMode != "off") {
                inherit (hostPolicy.metadata) name;
                object = hostPolicy;
              };
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
          }
        ))

        # D173: the host policy's audit mode, kept on this node's host
        # endpoint
        (lib.mkIf (modeActive && hostPolicyMode != "off") (
          kube.nixos.mkHostPolicyMode {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            mode = hostPolicyMode;
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
          }
        ))

        # The distro's registries.yaml, written before it starts
        (lib.mkIf (modeActive && (settings.registries.mirrors != {} || settings.registries.configs != {})) (
          kube.nixos.mkRegistries {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            file = "/etc/rancher/${name}/registries.yaml";
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
            inherit (settings) registries;
            passwords = registryPasswords;
          }
        ))

        # DP-F19, DP-K13: the agent runs the profile's datapath (BPF host
        # routing, socket LB, netkit, bandwidth manager), on every node
        (lib.mkIf modeActive (
          kube.nixos.mkDatapathCheck {
            inherit pkgs;
            namePrefix = "${name}-${instanceName}";
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
            expect = {
              hostRouting = "BPF";
              socketLB = true;
              inherit (ciliumStatic.bpf) datapathMode;
              bandwidthManager = ciliumStatic.bandwidthManager.enabled;
              congestionControl =
                if !ciliumStatic.bandwidthManager.enabled
                then "none"
                else if ciliumStatic.bandwidthManager.bbr
                then "bbr"
                else "cubic";
              # D100: jiffies when the profile probes for them (Linux has
              # the BPF helper since 5.5)
              clockSource =
                if ciliumStatic.bpfClockProbe or false
                then "jiffies"
                else "ktime";
            };
          }
        ))

        # The bootstrap bundle and its apply oneshot on the clusterInit
        # server ONLY: the one writer (D40; owner 2026-12-05). It applies
        # and prunes the bundle and stores the guard copy with it. No
        # other server holds the bundle, so none on an older generation
        # can write it. Cilium, its BGP and LB-IPAM objects and the
        # guards are always Nix-owned (D43, R23): there is no off-ramp.
        (lib.mkIf (modeActive && isInit) (
          kube.mkBootstrapApply {
            inherit config pkgs instanceName kubeconfigPath;
            namePrefix = name;
            nodeName = machine.name;
            inherit (distro) serverUnit;
            bundle =
              if ingresses == []
              then bundle.path
              else
                pkgs.runCommand "clan-bootstrap-${instanceName}-with-crds.yaml" {} ''
                  for part in ${lib.escapeShellArgs (kube.ingress.manifests inputs.org-pkgs.lib ingresses)} ${bundle.path}; do
                    echo ---
                    cat "$part"
                    echo
                  done > $out
                '';
            crdOfKind = kube.topolvm.crdOfKind settings // lib.optionalAttrs (ingresses != []) kube.ingress.crdOfKind;
          }
        ))

        # The guards keeper on EVERY server (DP-K10, DP-K11, DP-K13): a
        # timer restores absent guards from the cluster's copy (never
        # from this server's generation), proves every policy by
        # behaviour and re-judges the Services. The writer being down
        # stops no guard.
        (lib.mkIf (modeActive && isServer) (
          kube.mkGuardsKeeper {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            inherit (kube.render) guardCopy mutatedFields;
            refuseHelmCharts = distro.refuseHelmCharts or false;
            guardFiles = map (policy: "${ciliumLib.staticPolicyPath}/${policy.name}.yaml") guardPolicies;
            adminKubeconfig = config.clan.core.vars.generators."kube-admin-kubeconfig-${instanceName}".files."kubeconfig.yaml".path;
            nodeName = machine.name;
          }
        ))

        # DP-F22: a node shutdown leaves no Failed pods behind: on every
        # server; one acts per tick
        (lib.mkIf (modeActive && isServer) (
          kube.mkShutdownLeftovers {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            nodeName = machine.name;
          }
        ))

        # D96: Relay is told of every node of the mesh (CM06): on every
        # server of a cluster with peers; one acts per tick
        (lib.mkIf (modeActive && isServer && (meshResolved.peerConfigs or []) != []) (
          kube.mkHubblePeers {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            nodeName = machine.name;
          }
        ))

        # The ClusterMesh apiserver TLS secrets from clan vars (D60) on
        # the clusterInit node — after the bundle created the apiserver
        # objects. Key material never enters the bundle/Nix store.
        (lib.mkIf (modeActive && isInit) (
          kube.mkClustermeshSecretsApply {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            bootstrapUnit = "${name}-${instanceName}-bootstrap-apply.service";
            files = config.clan.core.vars.generators."kube-clustermesh-${instanceName}".files;
          }
        ))

        # The Hubble TLS secrets from clan vars (D96) on the clusterInit
        # node, before the bundle creates the agents and Relay.
        (lib.mkIf (modeActive && isInit) (
          kube.mkHubbleSecretsApply {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            bootstrapUnit = "${name}-${instanceName}-bootstrap-apply.service";
            files = config.clan.core.vars.generators."kube-hubble-${instanceName}".files;
          }
        ))

        # The TopoLVM webhook certificate from clan vars (D167, D171) on
        # the clusterInit node, before the bundle creates the controller.
        (lib.mkIf (modeActive && isInit && topolvmExtender) (
          kube.mkTopolvmSecretsApply {
            inherit pkgs instanceName kubeconfigPath;
            namePrefix = name;
            inherit (distro) serverUnit;
            inherit (topolvmLib) namespace;
            secretName = topolvmSecretName;
            bootstrapUnit = "${name}-${instanceName}-bootstrap-apply.service";
            files = config.clan.core.vars.generators.${topolvmGenerator}.files;
          }
        ))

        # specs/topolvm.md §4.2: `lvmd` on the host, on a machine with a
        # device class. It runs LVM for the node plugin, which reaches it
        # on its socket; it never creates, extends, removes or wipes a
        # volume group or a thin pool (disko, in the machine's config,
        # owns them). A missing one stops `lvmd` with the reason, never
        # the node: nothing requires this unit.
        (lib.mkIf (modeActive && topolvmClasses != []) (let
          lvm = lib.getExe' config.services.lvm.package "lvm";
          classes = map (class: settings.storage.topolvm.deviceClasses.${class} // {name = class;}) topolvmClasses;
          thin = lib.any (class: class.type == "thin") classes;
          lvmdConfig = pkgs.writeText "lvmd-${instanceName}.yaml" (builtins.toJSON (kube.topolvm.lvmdConfig {
            inherit settings lvm;
            names = topolvmClasses;
            socket = topolvmLib.lvmdSocket;
          }));
          socketDir = dirOf topolvmLib.lvmdSocket;
          # udev activates a volume group when its disks appear, with no
          # unit to order after: wait a little for it, then say what is
          # missing
          check = pkgs.writeShellScript "${lvmdUnit}-check" ''
            set -u
            missing() {
              ${lib.concatMapStrings (class: ''
                if ! ${lvm} vgs --noheadings -o vg_name ${lib.escapeShellArg class.volumeGroup} >/dev/null 2>&1; then
                  printf ' volume group %s (device class %s);' ${lib.escapeShellArg class.volumeGroup} ${lib.escapeShellArg class.name}
                ${lib.optionalString (class.type == "thin") ''
                  elif [ "$(${lvm} lvs --noheadings -o lv_attr ${lib.escapeShellArg "${class.volumeGroup}/${class.thinPool}"} 2>/dev/null | ${pkgs.coreutils}/bin/tr -d ' ' | ${pkgs.coreutils}/bin/cut -c1)" != t ]; then
                    printf ' thin pool %s (device class %s);' ${lib.escapeShellArg "${class.volumeGroup}/${class.thinPool}"} ${lib.escapeShellArg class.name}
                ''}
                fi
              '')
              classes}
            }
            deadline=$((SECONDS + 30))
            while :; do
              lacking=$(missing)
              [ -z "$lacking" ] && exit 0
              [ "$SECONDS" -ge "$deadline" ] && break
              ${pkgs.coreutils}/bin/sleep 2
            done
            echo "${lvmdUnit}: LVMD NOT STARTED: missing on this machine:$lacking TopoLVM provisions nothing here until it exists. The service never creates a volume group or a thin pool: declare it with disko in the machine's config (specs/topolvm.md)" >&2
            exit 1
          '';
        in {
          services.lvm = {
            enable = true;
            # thin_check in lvm.conf: without it LVM activates no thin pool
            boot.thin.enable = lib.mkIf thin true;
          };
          # The node plugin mounts this directory from the host: it must
          # outlive an lvmd restart, or the pod keeps the old, empty one.
          # Root only: a pod reaches lvmd through the node plugin alone.
          systemd = {
            tmpfiles.rules = ["d ${socketDir} 0700 root root -"];
            services.${lvmdUnit} = {
              description = "TopoLVM lvmd of ${instanceName}: LVM volumes for the node plugin";
              wantedBy = ["multi-user.target"];
              after = ["local-fs.target" "lvm2-monitor.service" "systemd-tmpfiles-setup.service"];
              # the kubelet finds the socket when the node plugin starts
              before = [
                (
                  if isServer
                  then distro.serverUnit
                  else distro.agentUnit
                )
              ];
              restartTriggers = [lvmdConfig];
              unitConfig.StartLimitIntervalSec = 0;
              serviceConfig = {
                Type = "simple";
                UMask = "0077";
                ExecStartPre = check;
                # no metrics listener on the host (lvmd's default is :8080)
                ExecStart = "${pkgs.lvmd}/bin/lvmd --config=${lvmdConfig} --metrics-bind-address=";
                Restart = "on-failure";
                RestartSec = 15;
                RestartForceExitStatus = "SIGPIPE";
              };
            };
          };
        }))

        # Offline resolution of the bundle's digest-pinned image
        # references (D26/D40 airgap): tag each preloaded image with
        # its name@digest alias on every node. Only when the default
        # preload set is in effect (x86_64; an admin packages.images
        # override owns its own digest resolution).
        (lib.mkIf (modeActive && pkgs.stdenv.hostPlatform.isx86_64 && settings.packages.images == []) (
          kube.mkImageDigestAliases {
            inherit pkgs instanceName;
            runtimeUnit =
              if isServer
              then distro.serverUnit
              else distro.agentUnit;
            images = pinnedImageTriples;
          }
        ))
      ];
    };
  };
in {
  _class = "clan.service";
  manifest = {
    inherit name;
    description = "Thin ${distro.displayName} Kubernetes cluster on lib/kube-cluster";
    categories = ["System"];
    readme = builtins.readFile distro.readme;
    exports = {
      # D58: the transport is consumed through the GENERIC node_transport
      # schemaVersion 1 export only — never provider-specific exports.
      inputs = [
        "node_transport"
        # the tailnet link of a headscale client
        "private_network"
        # D71: the default-route link of each member
        "netif"
        # D71: the WAN of a member that is a router
        "router"
        # edge ECMP: a backend's edge tunnels, a border's uplink
        "edge"
        # DP-K22: the Lease of a floating-ip instance on this cluster
        "floating_ip"
        # DP-K20, DP-K24: what the fleet's host services ask and offer
        "host_service"
        # specs/ingress.md §10.2: the instances that read this cluster
        "ingress"
        # specs/ingress.md §9.1: who reads the logs of proxies here
        "ingress_logs"
      ];
      out = ["kube_cluster" "tailnet"];
    };
  };

  roles.server = {
    description = "${distro.displayName} server (runs the control plane and, by default, workloads).";
    interface = roleInterface;
    perInstance = perInstanceFn;
  };

  roles.agent = {
    description = "${distro.displayName} agent (worker node).";
    interface = roleInterface;
    perInstance = perInstanceFn;
  };

  roles.elastic = {
    description = "The image of ${distro.displayName} workers that come and go: one machine here, any number of them at the provider, none in the inventory.";
    interface = roleInterface;
    perInstance = perInstanceFn;
  };
}
