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
  cidrs,
  hashCiliumId,
  cidrLib,
}: let
  # Resolve CIDRs from explicit options or derive them from the RESOLVED
  # cilium id (hashed default or explicit pin, §6.2). Returns the combined
  # dual-stack strings (distro config) plus the per-family components and
  # clusterDNS (exports/pools/assertions consume the structure).
  #
  # clusterDNS: the 10th address of the service v4 CIDR when explicit,
  # else derived from the resolved id (10.<2id>.0.10 — identical to the
  # derivation when the service CIDR is derived).
  resolveCidrs = {
    settings,
    ciliumId,
  }: let
    derived = cidrs ciliumId;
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
    clusterDNS =
      if settings.network.serviceCIDRv4 != null
      then cidrLib.addressAt settings.network.serviceCIDRv4 10
      else derived.clusterDNS;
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
      # D49/D72: pod CIDR containment is asserted against these constants
      # (assertions.nix); an override would masquerade peer-cluster pods.
      ++ lib.optional (merged.ipv4NativeRoutingCIDR != "10.0.0.0/8")
      "ipv4NativeRoutingCIDR '${merged.ipv4NativeRoutingCIDR}' contradicts the native-routing CIDR 10.0.0.0/8 (D49/D72)"
      ++ lib.optional (merged.ipv6NativeRoutingCIDR != "fd10::/16")
      "ipv6NativeRoutingCIDR '${merged.ipv6NativeRoutingCIDR}' contradicts the native-routing CIDR fd10::/16 (D49/D72)"
      ++ lib.optional (merged.MTU != transportFacts.mtu)
      "MTU ${toString merged.MTU} contradicts the transport-derived MTU ${toString transportFacts.mtu} (D58)"
      ++ lib.optional (merged.nodePort.directRoutingDevice != transportFacts.directRoutingDevice)
      "nodePort.directRoutingDevice '${merged.nodePort.directRoutingDevice}' contradicts the transport-derived device '${transportFacts.directRoutingDevice}' (D58)"
      ++ lib.optional (droppedDevices != [])
      "devices '${merged.devices}' drops transport datapath interface(s): ${lib.concatStringsSep ", " droppedDevices} (D58)"
      # D78 (specs/design-kube.md §3.5): a Service's source ranges guard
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
          id =
            if settings.cilium.id != null
            then settings.cilium.id
            else hashCiliumId instanceName;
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
          # D78 (specs/design-kube.md §3.5): `loadBalancerSourceRanges`
          # guards every front of a Service, its NodePort included
          # (Cilium's default guards the LoadBalancer address only)
          "bpf-lb-source-range-all-types" = true;
        };
        ipv4NativeRoutingCIDR = "10.0.0.0/8";
        ipv6NativeRoutingCIDR = "fd10::/16";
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
        # without BGP resources; D9's bgp.enable controls those resources.
        bgpControlPlane.enabled = true;
        ipv4.enabled = true;
        ipv6.enabled = true;
        enableIPv4Masquerade = true;
        enableIPv6Masquerade = true;
        bpf = {
          masquerade = true;
          tproxy = true;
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
      maxConnectedClusters = settings.mesh.maxConnectedClusters;
      nodePortAddresses = map hostCidr nodeAddresses;
    };
  in
    if bad != ""
    then throw "kube-cluster/${instanceName}: cilium.helmValues contradicts the transport-derived profile: ${bad}"
    else merged;
}
