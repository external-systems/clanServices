# The per-cluster Cilium profile (specs/kube.md §4, D95). Every static
# value is the pkgs profile's (org-pkgs pkgs/cilium/values.nix), rendered
# into the committed base manifest. mkCiliumValues produces only the
# per-cluster facts (bundle.nix `knownProfilePaths`); the admin's cilium.helmValues may
# name those keys only and merge on top. bundle.nix profilePatches
# translates them into typed-tree patches (cilium-config ConfigMap data,
# KPR env, operator replicas); the chart is never re-run (D26: zero IFD).
#
# D58: devices, directRoutingDevice and MTU derive from the generic
# node_transport export (via transport.nix) and admin overrides cannot
# contradict them — post-merge violations throw here.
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

  # Post-merge invariant (D58 / invariant 23): an admin's
  # cilium.helmValues cannot contradict the derived per-cluster facts: the
  # native-routing CIDRs (D49), the transport-derived devices, direct
  # routing device and MTU, the NodePort addresses (D69) and the mesh size
  # (D60 uniformity).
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
      # D49/D72: pod and Service CIDR containment is asserted against
      # `network.nativeRoutingCIDRv4/v6` (assertions.nix); a helm-value
      # override would masquerade peer-cluster pods.
      lib.optional (merged.ipv4NativeRoutingCIDR != nativeRoutingCIDRv4)
      "ipv4NativeRoutingCIDR '${merged.ipv4NativeRoutingCIDR}' contradicts network.nativeRoutingCIDRv4 ${nativeRoutingCIDRv4} (D49/D72); set the option instead"
      ++ lib.optional (merged.ipv6NativeRoutingCIDR != nativeRoutingCIDRv6)
      "ipv6NativeRoutingCIDR '${merged.ipv6NativeRoutingCIDR}' contradicts network.nativeRoutingCIDRv6 ${nativeRoutingCIDRv6} (D49/D72); set the option instead"
      ++ lib.optional (merged.MTU != transportFacts.mtu)
      "MTU ${toString merged.MTU} contradicts the transport-derived MTU ${toString transportFacts.mtu} (D58, DP-F16)"
      ++ lib.optional (merged.nodePort.directRoutingDevice != transportFacts.directRoutingDevice)
      "nodePort.directRoutingDevice '${merged.nodePort.directRoutingDevice}' contradicts the transport-derived device '${transportFacts.directRoutingDevice}' (D58)"
      ++ lib.optional (droppedDevices != [])
      "devices '${merged.devices}' drops transport datapath interface(s): ${lib.concatStringsSep ", " droppedDevices} (D58)"
      # D69: NodePorts answer on the node addresses only
      ++ lib.optional ((merged.nodePort.addresses or []) != nodePortAddresses)
      "nodePort.addresses must be the members' node addresses; another list moves where NodePorts answer (D69)"
      ++ lib.optional (merged.clustermesh.maxConnectedClusters != maxConnectedClusters)
      "clustermesh.maxConnectedClusters must match mesh.maxConnectedClusters (${toString maxConnectedClusters}) — group uniformity is fleet-asserted (D60)"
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
    # On the tailnet no node address is known: its ranges instead, so a
    # NodePort never answers on an uplink's address.
    nodePortRanges ? [],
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
        inherit k8sServiceHost k8sServicePort;
        # D49: the native ranges are an option (network.nativeRoutingCIDRv4/v6)
        ipv4NativeRoutingCIDR = settings.network.nativeRoutingCIDRv4;
        ipv6NativeRoutingCIDR = settings.network.nativeRoutingCIDRv6;
        devices = lib.concatStringsSep " " (lib.unique transportFacts.interfaces);
        # D69: Cilium serves a NodePort in eBPF, before the node firewall,
        # on every `devices` link. Limit it to the node addresses.
        nodePort = {
          inherit (transportFacts) directRoutingDevice;
          addresses = map hostCidr nodeAddresses ++ nodePortRanges;
        };
        MTU = transportFacts.mtu;
        operator.replicas =
          if memberCount >= 2
          then 2
          else 1;
        # D60: group-uniform (fleet-asserted)
        clustermesh = {inherit (settings.mesh) maxConnectedClusters;};
      }
      settings.cilium.helmValues;

    bad = contradictions {
      inherit merged transportFacts;
      inherit (settings.network) nativeRoutingCIDRv4 nativeRoutingCIDRv6;
      maxConnectedClusters = settings.mesh.maxConnectedClusters;
      nodePortAddresses = map hostCidr nodeAddresses ++ nodePortRanges;
    };
  in
    if bad != ""
    then throw "kube-cluster/${instanceName}: cilium.helmValues contradicts the transport-derived profile: ${bad}"
    else merged;
}
