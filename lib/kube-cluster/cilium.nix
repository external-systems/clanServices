# The canonical Cilium profile (SPEC §6.4). mkCiliumValues produces the
# profile tree; the admin's cilium.helmValues merge on top (override hatch).
# The profile is the intermediate language only — it is translated into
# kubenix typed-tree patches (cilium-config ConfigMap data + KPR env) by
# bundle.nix profilePatches; the chart is never re-run (D26: zero IFD).
#
# D58: devices, directRoutingDevice and MTU derive from the generic
# node_transport export (via transport.nix) and admin overrides cannot
# contradict them — post-merge violations throw here. Routing is always
# native (D72): an override to tunnel mode throws too.
{
  lib,
  cidrLib,
}: let
  # Resolve CIDRs from explicit options or derive them from the RESOLVED
  # cilium id (hashed default or explicit pin, §6.2). Returns the combined
  # dual-stack strings (distro config) plus the per-family components and
  # clusterDNS (exports/pools/assertions consume the structure).
  #
  # clusterDNS: the 10th address of the service v4 CIDR (10.<2id>.0.10
  # when the service CIDR is derived).
  resolveCidrs = {
    settings,
    ciliumId,
  }: let
    explicitPod = settings.network.podCIDRv4 != null || settings.network.podCIDRv6 != null;
    explicitService = settings.network.serviceCIDRv4 != null || settings.network.serviceCIDRv6 != null;

    podCIDRv4 =
      if explicitPod
      then settings.network.podCIDRv4
      else "10.${toString (ciliumId * 2 - 1)}.0.0/16";
    podCIDRv6 =
      if explicitPod
      then settings.network.podCIDRv6
      else "fd10:${toString (ciliumId * 2 - 1)}::/56";
    serviceCIDRv4 =
      if explicitService
      then settings.network.serviceCIDRv4
      else "10.${toString (ciliumId * 2)}.0.0/16";
    serviceCIDRv6 =
      if explicitService
      then settings.network.serviceCIDRv6
      else "fd10:${toString (ciliumId * 2)}::/112";

    join = lib.concatStringsSep ",";
  in {
    clusterCidr = join (
      lib.filter (x: x != null) [
        podCIDRv4
        podCIDRv6
      ]
    );
    serviceCidr = join (
      lib.filter (x: x != null) [
        serviceCIDRv4
        serviceCIDRv6
      ]
    );
    clusterDNS = cidrLib.addressAt serviceCIDRv4 10;
    inherit
      podCIDRv4
      podCIDRv6
      serviceCIDRv4
      serviceCIDRv6
      ;
  };

  # Post-merge invariant (D58 / invariant 23): admin helm-values overrides
  # cannot contradict native routing (D72) or the transport-derived devices,
  # directRoutingDevice or MTU, and cannot disable the ClusterMesh subsystem
  # or desync maxConnectedClusters from the mesh setting (D60 uniformity).
  contradictions = {
    merged,
    transportFacts,
    maxConnectedClusters,
    # D49: the cluster's `network.nativeRoutingCIDRv4/v6`
    nativeRoutingCIDRv4 ? "10.0.0.0/8",
    nativeRoutingCIDRv6 ? "fd10::/16",
    # the rendered nodePort.addresses (D69)
    nodePortAddresses ? merged.nodePort.addresses or [],
  }: let
    mergedDevices = lib.splitString " " (merged.devices or "");
    droppedDevices = lib.filter (d: !(lib.elem d mergedDevices)) transportFacts.interfaces;
  in
    lib.concatStringsSep "; " (
      lib.optional (merged.routingMode != "native")
      "routingMode '${merged.routingMode}' is not native; Cilium tunnel mode was removed (D72)"
      ++ lib.optional (merged ? tunnelProtocol)
      "tunnelProtocol ${builtins.toJSON merged.tunnelProtocol} is set; Cilium tunnel mode was removed (D72)"
      # D49/D72: pod and Service CIDR containment is asserted against
      # `network.nativeRoutingCIDRv4/v6` (assertions.nix); a helm-value
      # override would masquerade peer-cluster pods.
      ++ lib.optional (merged.ipv4NativeRoutingCIDR != nativeRoutingCIDRv4)
      "ipv4NativeRoutingCIDR '${merged.ipv4NativeRoutingCIDR}' contradicts network.nativeRoutingCIDRv4 ${nativeRoutingCIDRv4} (D49/D72); set the option instead"
      ++ lib.optional (merged.ipv6NativeRoutingCIDR != nativeRoutingCIDRv6)
      "ipv6NativeRoutingCIDR '${merged.ipv6NativeRoutingCIDR}' contradicts network.nativeRoutingCIDRv6 ${nativeRoutingCIDRv6} (D49/D72); set the option instead"
      # DP-F19: the fast path, no fallback. Legacy host routing hands
      # every pod packet to the netfilter stack.
      ++ lib.optional (merged.bpf.hostLegacyRouting or false)
      "bpf.hostLegacyRouting cannot be turned on: BPF host routing is the only fast path (DP-F19)"
      # DP-K13: a member or a pod is translated at connect() and never
      # judged by a Service's source ranges
      ++ lib.optional (!(merged.socketLB.enabled or false))
      "socketLB.enabled cannot be turned off: members and pods reach Services through connect() translation (DP-K13)"
      # Cilium: BPF TPROXY does not work with netkit devices
      ++ lib.optional ((merged.bpf.datapathMode or "veth") != "veth" && (merged.bpf.tproxy or false))
      "bpf.tproxy cannot be on with bpf.datapathMode '${merged.bpf.datapathMode}': Cilium's BPF TPROXY is incompatible with netkit"
      ++ lib.optional (merged.MTU != transportFacts.mtu)
      "MTU ${toString merged.MTU} contradicts the transport-derived MTU ${toString transportFacts.mtu} (D58)"
      ++ lib.optional (merged.nodePort.directRoutingDevice != transportFacts.directRoutingDevice)
      "nodePort.directRoutingDevice '${merged.nodePort.directRoutingDevice}' contradicts the transport-derived device '${transportFacts.directRoutingDevice}' (D58)"
      ++ lib.optional (droppedDevices != [])
      "devices '${merged.devices}' drops transport datapath interface(s): ${lib.concatStringsSep ", " droppedDevices} (D58)"
      # D78 (specs/kube.md): a Service's source ranges guard
      # every front of the Service, its NodePort included
      ++ lib.optional (!(merged.extraConfig."bpf-lb-source-range-all-types" or false))
      "extraConfig.bpf-lb-source-range-all-types cannot be turned off: a Service's source ranges would not guard its NodePort (D78)"
      # D69: NodePorts answer on the node addresses only
      ++ lib.optional ((merged.nodePort.addresses or []) != nodePortAddresses)
      "nodePort.addresses must be the members' node addresses; another list moves where NodePorts answer (D69)"
      ++ lib.optional (!(merged.clusterMesh.enable or false))
      "clusterMesh.enable cannot be disabled — every cluster runs the clustermesh plane from first boot (D60)"
      ++ lib.optional
      ((merged.clusterMesh.maxConnectedClusters or maxConnectedClusters) != maxConnectedClusters)
      "clusterMesh.maxConnectedClusters must match mesh.maxConnectedClusters (${toString maxConnectedClusters}) — group uniformity is fleet-asserted (D60)"
    );
in {
  inherit resolveCidrs contradictions;

  mkCiliumValues = {
    settings,
    # transport facts from transport.nix resolve (D58):
    # { interfaces = [ <linux names> ]; mtu = <derived>;
    # directRoutingDevice; } — devices covers EVERY exported datapath
    # interface (one per adjacency on the fabric) and the MTU is the
    # minimum interface MTU.
    transportFacts,
    instanceName,
    # the resolved Cilium cluster id (kube.resolveCiliumId)
    ciliumId,
    k8sServiceHost,
    k8sServicePort ? 6443,
    # D69: every member's node addresses. NodePorts answer on these and
    # on no other address of a `devices` link. Empty: Cilium's default
    # (the first address of every device).
    nodeAddresses ? [],
    # The operator hands out pod CIDRs and LoadBalancer addresses: two
    # replicas (leader election) once the cluster has two nodes, so one
    # node down does not stop it (specs/gateway.md §16.3).
    memberCount ? 1,
  }: let
    hostCidr = address:
      if lib.hasInfix ":" address
      then "${address}/128"
      else "${address}/32";
    merged =
      lib.recursiveUpdate {
        cluster = {
          name = instanceName;
          id = ciliumId;
        };
        kubeProxyReplacement = true;
        inherit k8sServiceHost k8sServicePort;
        # D49/D72: native routing only; auto-direct-node-routes stays
        # false — remote pod routes ride the transport (FRR/Zebra).
        routingMode = "native";
        autoDirectNodeRoutes = false;
        # Cilium 1.20 requires its datapath rules for KPR/BPF masquerade;
        # iptables-nft keeps them on the host's nftables backend (D55).
        extraConfig = {
          "install-iptables-rules" = true;
          # D78 (specs/kube.md): `loadBalancerSourceRanges`
          # guards every front of a Service, its NodePort included
          # (Cilium's default guards the LoadBalancer address only)
          "bpf-lb-source-range-all-types" = true;
        };
        # D49: the native ranges are an option (network.nativeRoutingCIDRv4/v6)
        ipv4NativeRoutingCIDR = settings.network.nativeRoutingCIDRv4;
        ipv6NativeRoutingCIDR = settings.network.nativeRoutingCIDRv6;
        devices = lib.concatStringsSep " " (lib.unique transportFacts.interfaces);
        nodePort.directRoutingDevice = transportFacts.directRoutingDevice;
        # D69: Cilium serves a NodePort in eBPF, before the node firewall,
        # on every `devices` link. Limit it to the node addresses.
        nodePort.addresses = map hostCidr nodeAddresses;
        MTU = transportFacts.mtu;
        ipam.mode = "multi-pool";
        # DP-K21: every LoadBalancer address comes from an LB-IPAM pool.
        # No Node IPAM: two Services shared one node address and port
        # there, and a Service on a node address takes the node's own
        # ports past its firewall. A Service that names no pool gets no
        # address. servicelb stays disabled (D42).
        defaultLBServiceIPAM = "lbipam";
        nodeIPAM.enabled = false;
        # D41: explicit pools use the BGP class for LB-IPAM allocation even
        # without BGP resources; the BGP resources are always rendered (D83).
        bgpControlPlane.enabled = true;
        ipv4.enabled = true;
        ipv6.enabled = true;
        enableIPv4Masquerade = true;
        enableIPv6Masquerade = true;
        bpf = {
          masquerade = true;
          # Off for netkit (Cilium: BPF TPROXY does not work with netkit
          # devices). The L7 proxy then uses iptables TPROXY rules,
          # which `install-iptables-rules` keeps on the nft backend (D55).
          tproxy = false;
          # DP-F19: BPF host routing, set explicitly. Cilium falls back
          # to legacy routing silently when a requirement is missing;
          # the datapath check on every node then fails (nixos.nix).
          hostLegacyRouting = false;
          # netkit pod devices (kernel 6.7 or newer): host-like latency
          # for pods. Needs BPF host routing. The host side keeps the
          # `lxc` names, so the firewall and forward groups are unchanged.
          datapathMode = "netkit";
        };
        # DP-K13: socket LB, explicit. kube-proxy-replacement turns it on
        # anyway (probe 2026-12-05); the key says so instead of `false`.
        socketLB.enabled = true;
        # Pod egress shaping: fq qdiscs on Cilium's devices and BBR for
        # pods (kernel 5.18 or newer), for lossy, high-RTT cross-cloud
        # paths. Bandwidth limits do not apply to pods an egress L7
        # policy selects.
        bandwidthManager = {
          enabled = true;
          bbr = true;
        };
        cni = {
          chainingMode = "none";
          exclusive = true;
        };
        operator.replicas =
          if memberCount >= 2
          then 2
          else 1;
        gatewayAPI.enabled = false;
        ingressController.enabled = false;
        loadBalancer.algorithm = "maglev";
        pmtuDiscovery.enabled = true;
        # D60: the ClusterMesh control plane is part of the canonical
        # profile — every eligible cluster runs it from first boot
        # (singletons peer with nobody). maxConnectedClusters is
        # group-uniform (fleet-asserted).
        clusterMesh = {
          enable = true;
          inherit (settings.mesh) maxConnectedClusters;
        };
      }
      settings.cilium.helmValues;

    bad = contradictions {
      inherit merged transportFacts;
      inherit (settings.network) nativeRoutingCIDRv4 nativeRoutingCIDRv6;
      maxConnectedClusters = settings.mesh.maxConnectedClusters;
      nodePortAddresses = map hostCidr nodeAddresses;
    };
  in
    if bad != ""
    then throw "kube-cluster/${instanceName}: cilium.helmValues contradicts the transport-derived profile: ${bad}"
    else merged;
}
