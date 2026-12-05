# ClusterMesh placement and exposure resolution (SPEC.md §6.5, D54/D60, D83).
#
# One resolution seam shared by both distro services: the bundle (apiserver
# Deployment/Service patches + peer remote configs), the cert SANs (clan
# vars), and the kube_cluster export all see the same facts.
#
#   placement = voters (default) | workers | all | labels
#   exposure  = the internal LoadBalancer VIP only (D83), ETP Local
#
# Full peering within one mesh group is the default; explicit mesh.peers is
# selective (symmetric + same-group, fleet-asserted in fleet-checks.nix).
# Peers dial a cluster through its PUBLISHED endpoint: the pinned IPv4
# VIP at fabric-pool offset 79.
#
# Group uniformity (maxConnectedClusters) is
# NOT checked here — it needs every group member's export and lives in
# fleet-checks.nix.
{lib}: let
  cidrLib = import ./cidr.nix {inherit lib;};
  bgpLib = import ./bgp.nix {inherit lib;};

  # D10-locked host offset of the internal clustermesh-apiserver IPv4 VIP.
  vipOffset = 79;

  # Every cluster node's clan-declared + generated labels (the only labels
  # selectable by placement = labels, D60).
  effectiveLabels = {
    instanceName,
    role,
    machineName,
    settings,
  }:
    {
      cluster = instanceName;
      inherit role machineName;
      "topology.kubernetes.io/region" =
        if settings.topology.region != null
        then settings.topology.region
        else instanceName;
      "topology.kubernetes.io/zone" =
        if settings.topology.zone != null
        then settings.topology.zone
        else instanceName;
    }
    // settings.nodeLabels;
in rec {
  inherit effectiveLabels;

  # The pinned internal IPv4 VIP (D60): host offset 79 of the
  # <instance>-fabric pool's IPv4 block (D10).
  meshVips = {
    ciliumId,
    settings,
  }: let
    blocks = bgpLib.fabricBlocks {inherit ciliumId settings;};
  in {
    ipv4 = cidrLib.addressAt blocks.v4 vipOffset;
  };

  # Select the placement-eligible member machines (D60). roleMembers:
  # [ { machineName, role, settings } ] (settings.nodeLabels included).
  selectEligible = {
    instanceName,
    settings,
    roleMembers,
  }: let
    roleOf = r: lib.filter (m: m.role == r) roleMembers;
    matches = m: let
      labels = effectiveLabels {
        inherit instanceName;
        inherit (m) role machineName settings;
      };
    in
      lib.all (k: labels ? ${k} && labels.${k} == settings.mesh.placementLabels.${k}) (
        builtins.attrNames settings.mesh.placementLabels
      );
  in
    if settings.mesh.placement == "voters"
    then map (m: m.machineName) (roleOf "server")
    else if settings.mesh.placement == "workers"
    then map (m: m.machineName) (roleOf "agent")
    else if settings.mesh.placement == "all"
    then map (m: m.machineName) roleMembers
    else
      # labels: only clan-declared/generated labels are selectable; the
      # selector must match at least one member (zero matches = eval error).
      if settings.mesh.placementLabels == {}
      then throw "kube-cluster/${instanceName}: mesh.placement = labels requires a non-empty mesh.placementLabels selector (D60)"
      else map (m: m.machineName) (lib.filter matches roleMembers);

  # The complete mesh resolution. members: [ { machineName, role, ipv4,
  # ipv6, settings } ] (roleMembers enriched with addresses). peers:
  # { name = <peer kube_cluster export> } of same-group clusters (self
  # excluded; defensive about missing exports — fleet-checks diagnoses).
  # fabricBlocks: { v4, v6 } of this cluster's fabric pool (D10, always
  # rendered).
  resolve = {
    instanceName,
    settings,
    ciliumId,
    domain,
    members,
    peers,
    fabricBlocks,
    # this cluster's IPv4 pod CIDR (a source range of the API Service)
    podCIDRv4 ? null,
  }: let
    inherit (settings) mesh;
    eligible = selectEligible {
      inherit instanceName settings;
      roleMembers = members;
    };

    who = "kube-cluster/${instanceName}";

    # --- placement / replicas ------------------------------------------
    eligible' =
      if eligible == []
      then throw "${who}: mesh placement '${mesh.placement}' (labels ${builtins.toJSON mesh.placementLabels}) matches zero cluster nodes (D60: zero matches is an eval error)"
      else eligible;

    # Forced through replicas, which pins it into the result: a
    # zero-match placement throws.
    eligibleCount = builtins.length eligible';

    replicas =
      if mesh.replicas != null
      then
        if mesh.replicas > eligibleCount
        then throw "${who}: mesh.replicas = ${toString mesh.replicas} exceeds the eligible node count ${toString eligibleCount} (placement '${mesh.placement}')"
        else mesh.replicas
      else lib.min 3 eligibleCount;

    # --- the internal VIP (D60, D83) ----------------------------------
    vips = meshVips {inherit ciliumId settings;};

    vipContained = assert cidrLib.contains fabricBlocks.v4 "${vips.ipv4}/32"
    || throw "${who}: internal ClusterMesh VIP ${vips.ipv4} escapes the fabric pool IPv4 block (${fabricBlocks.v4}) — the offset-79 VIP must be pool-contained (D60)"; true;

    # Cilium's clustermesh-apiserver listens on IPv4 only. The mesh data
    # plane stays dual-stack, but the control-plane endpoint is IPv4
    # (D60 amended 2026-10-26).
    published = ["https://${vips.ipv4}:2379"];

    sanIps = [
      "127.0.0.1"
      "::1"
      vips.ipv4
    ];
    sanDns = ["${instanceName}.mesh.${domain}"];

    # --- peers (defensive lookup; fleet-checks diagnoses the details) ----
    peerConfigs = lib.filter (p: p != null) (
      lib.mapAttrsToList (
        name: peer: let
          ep = peer.mesh.exposure.published or [];
        in
          if name == instanceName || ep == [] || (mesh.peers != null && !(lib.elem name mesh.peers))
          then null
          else {
            inherit name;
            endpoints = ep;
          }
      )
      peers
    );
    # DP-K8, DP-K25: the internal VIPs of the peers this cluster dials.
    # A pod keeps its own address toward them (nonMasqueradeCIDRs): BPF
    # masquerade would pick the egress link's transfer address, which no
    # peer's source ranges admit (k3s-clustermesh, 2026-12-04).
    peerVips = lib.unique (
      lib.concatMap (p: let
        vip = peers.${p.name}.mesh.exposure.vip4 or null;
      in
        lib.optional (vip != null) vip)
      peerConfigs
    );
    # D78, H22: who may dial the ClusterMesh API server's fronts: this
    # cluster's members, the members of every cluster of the mesh group,
    # and the pod CIDRs of all of them (a peer's KVStoreMesh dials from
    # its pod, which keeps its own address toward a peer's node and its
    # VIP: nonMasqueradeCIDRs). IPv4 only, as the Service is.
    sourceRanges = lib.unique (
      map (a: "${a}/32") (
        lib.concatMap (m: lib.optional (m.ipv4 != null) m.ipv4) members
        ++ lib.concatMap (
          peer: lib.concatMap (m: lib.optional ((m.ipv4 or null) != null) m.ipv4) (builtins.attrValues (peer.members or {}))
        ) (builtins.attrValues peers)
      )
      ++ lib.optional (podCIDRv4 != null) podCIDRv4
      ++ lib.concatMap (peer: lib.optional ((peer.network.podCIDRv4 or null) != null) peer.network.podCIDRv4) (builtins.attrValues peers)
    );
  in
    builtins.deepSeq vipContained {
      inherit
        sourceRanges
        peerVips
        eligible
        replicas
        published
        sanIps
        sanDns
        peerConfigs
        ;
      vip4 = vips.ipv4;
      pool = "${instanceName}-fabric";
      loadBalancerClass = "io.cilium/bgp-control-plane";
      annotations = {"lbipam.cilium.io/ips" = vips.ipv4;};
      # Pod scheduling: exact nodeSelector for the uniform placements;
      # nodeAffinity matchExpressions where the selection needs In/AND over
      # arbitrary labels (labels placement).
      selector =
        if mesh.placement == "labels"
        then null
        else if mesh.placement == "voters"
        then {
          "kubernetes.io/os" = "linux";
          cluster = instanceName;
          role = "server";
        }
        else if mesh.placement == "workers"
        then {
          "kubernetes.io/os" = "linux";
          cluster = instanceName;
          role = "agent";
        }
        else {
          "kubernetes.io/os" = "linux";
          cluster = instanceName;
        };
      machineAffinityTerms =
        if mesh.placement == "labels"
        then [
          {
            matchExpressions = lib.mapAttrsToList (k: v: {
              key = k;
              operator = "In";
              values = [v];
            }) ({cluster = instanceName;} // mesh.placementLabels);
          }
        ]
        else null;
      rollingUpdate = {
        maxSurge = 0;
        maxUnavailable = 1;
      };
      antiAffinity = {
        requiredDuringSchedulingIgnoredDuringExecution = [
          {
            labelSelector.matchLabels."k8s-app" = "clustermesh-apiserver";
            topologyKey = "kubernetes.io/hostname";
          }
        ];
      };
    };

  # One remote-cluster entry of the cilium-clustermesh / cilium-kvstoremesh
  # secrets: the etcd client config the agents/kvstoremesh read from the
  # projected /var/lib/cilium/clustermesh volume. mTLS identity comes from
  # the common-etcd-client cert (the local cluster's remote cert, CN
  # remote-<instance>, authorized on the peer by its users.yaml entry).
  remoteClusterConfig = {endpoints}:
    lib.concatStringsSep "\n" (
      ["endpoints:"]
      ++ map (e: "- ${e}") endpoints
      ++ [
        "trusted-ca-file: /var/lib/cilium/clustermesh/common-etcd-client-ca.crt"
        "key-file: /var/lib/cilium/clustermesh/common-etcd-client.key"
        "cert-file: /var/lib/cilium/clustermesh/common-etcd-client.crt"
      ]
    );

  # The clustermesh-remote-users configmap (mounted into the apiserver's
  # etcd-users-config volume): one etcd user per peer cluster, all bound to
  # the shared read-only `remote` role the etcdinit creates (upstream
  # format: users: [{name: remote-<cluster>, role: remote}]).
  remoteUsersYaml = peerConfigs:
    lib.concatStringsSep "\n" (
      ["users:"]
      ++ lib.concatMap (p: [
        "- name: remote-${p.name}"
        "  role: remote"
      ])
      peerConfigs
    )
    + "\n";

  # --- bundle fragments (kubenix typed tree) -------------------------------

  # The clustermesh-apiserver Deployment patches over the committed base
  # manifest object: placement (nodeSelector/nodeAffinity), required
  # hostname anti-affinity, replicas, and the D60 rolling update
  # (maxSurge=0 / maxUnavailable=1). The --max-connected-clusters args are
  # patched post-render in bundle.nix (list-surgical, chart-bump safe).
  apiserverDeploymentPatch = {mesh}: {
    "apps"."v1".Deployment."clustermesh-apiserver".spec = {
      replicas = lib.mkForce mesh.replicas;
      strategy = lib.mkForce {
        type = "RollingUpdate";
        inherit (mesh) rollingUpdate;
      };
      # D78 (specs/kube.md): a peer's agents dial this pod
      # before the mesh knows them, so they are `world` then; the label
      # lets them past the outside-to-pods policy. mTLS guards the port,
      # and the Service's source ranges guard its fronts.
      template.metadata.labels."clan.lol/outside" = "allow";
      template.spec = {
        affinity = lib.mkForce (
          {
            podAntiAffinity = mesh.antiAffinity;
          }
          // lib.optionalAttrs (mesh.machineAffinityTerms != null) {
            nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms =
              mesh.machineAffinityTerms;
          }
        );
        nodeSelector = lib.mkForce (
          if mesh.selector != null
          then mesh.selector
          else {"kubernetes.io/os" = "linux";}
        );
      };
    };
  };

  # The clustermesh-apiserver Service (D60/invariant 5, D83): type
  # LoadBalancer on the internal VIP, ETP Local, no NodePort allocated,
  # source ranges (D78, H22).
  apiserverServicePatch = {mesh}: {
    "core"."v1".Service."clustermesh-apiserver" = {
      metadata = {
        annotations = lib.mkForce mesh.annotations;
        labels."clan.lol/pool" = mesh.pool;
      };
      spec = {
        type = lib.mkForce "LoadBalancer";
        externalTrafficPolicy = lib.mkForce "Local";
        ports = lib.mkForce [
          {
            name = "etcd";
            port = 2379;
            targetPort = 2379;
            protocol = "TCP";
          }
        ];
        ipFamilies = lib.mkForce ["IPv4"];
        ipFamilyPolicy = lib.mkForce "SingleStack";
        loadBalancerClass = lib.mkForce mesh.loadBalancerClass;
        allocateLoadBalancerNodePorts = lib.mkForce false;
        loadBalancerSourceRanges = lib.mkForce mesh.sourceRanges;
      };
    };
  };

  # Base64 of an ASCII string (pure Nix; the peer Secrets below render as
  # `data`, K5).
  toBase64 = str: let
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    bytes = map lib.strings.charToInt (lib.stringToCharacters str);
    len = builtins.length bytes;
    byteAt = i:
      if i < len
      then builtins.elemAt bytes i
      else 0;
    char = n: builtins.substring n 1 alphabet;
    group = g: let
      i = g * 3;
      n = byteAt i * 65536 + byteAt (i + 1) * 256 + byteAt (i + 2);
      left = len - i;
    in
      char (n / 262144)
      + char (lib.mod (n / 4096) 64)
      + (
        if left > 1
        then char (lib.mod (n / 64) 64)
        else "="
      )
      + (
        if left > 2
        then char (lib.mod n 64)
        else "="
      );
  in
    lib.concatStrings (lib.genList group ((len + 2) / 3));

  # The peer remote configs: one key per peered cluster in BOTH the agent's
  # cilium-clustermesh secret and the kvstoremesh's cilium-kvstoremesh
  # secret. These secrets carry endpoint config ONLY (no key material — the
  # mTLS client cert projects from clustermesh-apiserver-remote-cert), so
  # they render into the bundle. `data`, not `stringData`: under SSA a key
  # that leaves `stringData` stays in the Secret (K5).
  peerSecrets = {
    manifestLabels,
    peerConfigs,
  }: {
    "core"."v1".Secret."cilium-clustermesh" = {
      metadata = {
        namespace = "kube-system";
        labels = manifestLabels;
      };
      data = lib.listToAttrs (
        map (p: {
          inherit (p) name;
          value = toBase64 (remoteClusterConfig {inherit (p) endpoints;});
        })
        peerConfigs
      );
    };
    "core"."v1".Secret."cilium-kvstoremesh" = {
      metadata = {
        namespace = "kube-system";
        labels = manifestLabels;
      };
      data = lib.listToAttrs (
        map (p: {
          inherit (p) name;
          value = toBase64 (remoteClusterConfig {inherit (p) endpoints;});
        })
        peerConfigs
      );
    };
  };

  # The eval-visible exposure facts (kube_cluster.mesh.exposure, schema 4).
  exportFacts = {mesh}: {
    inherit
      (mesh)
      replicas
      vip4
      loadBalancerClass
      published
      ;
  };
}
