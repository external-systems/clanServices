# The generic node_transport consumer (SPEC.md D58). k3s/rke2 (and this
# shared lib) consume ONLY the neutral schemaVersion 1 `node_transport`
# export — never provider service names or provider-specific exports.
# This module validates the transport profile and derives the
# Cilium-facing facts. Every transport is native routing through the
# node's local FRR (D72): Cilium routing-mode native, MTU = 16 bytes
# under the minimum interface MTU (DP-F16).
#
# Unsupported profiles (empty interface set, directRoutingDevice not
# naming an exported interface, schemaVersion != 1) throw at eval.
{lib}: let
  inherit (builtins) attrNames;
  fabric = import ./fabric.nix {inherit lib;};

  minOf = xs: lib.foldl' lib.min 65535 xs;

  sorted = lib.sort builtins.lessThan;
in {
  # Validate one machine's node_transport export and derive the facts.
  # transport: the export value (node_transport subtree), or null.
  resolve = {
    instanceName,
    machineName,
    transport,
  }:
    if transport == null
    then null
    else let
      who = "kube-cluster/${instanceName}/${machineName}";

      version = transport.schemaVersion or 0;
      interfaces = transport.interfaces or {};
      ifaceNames = attrNames interfaces;
      mtuOf = name: interfaces.${name}.mtu or 0;
      mtus = map mtuOf ifaceNames;
      directRoutingDevice = transport.directRoutingDevice or "";
      minMtu = minOf mtus;

      problems = lib.concatStringsSep "; " (
        lib.optional (
          version != 1
        ) "unsupported node_transport schemaVersion ${toString version} (only 1 is consumable, D58)"
        ++ lib.optional (ifaceNames == []) "no datapath interfaces exported"
        ++ lib.optional (
          mtus == [] || lib.any (m: !(m > 0)) mtus
        ) "every exported interface needs a positive MTU"
        # the pods need 1280 (IPv6) and 16 bytes of room under the link
        ++ lib.optional (
          mtus != [] && minMtu > 0 && minMtu < 1296
        ) "the smallest interface MTU is ${toString minMtu}: pods need 1296 at least (a pod MTU of 1280 plus 16, DP-F16). Raise the underlay MTU to 1376"
        ++ lib.optional (!(lib.elem directRoutingDevice ifaceNames))
        "directRoutingDevice '${directRoutingDevice}' does not name an exported interface (${lib.concatStringsSep ", " ifaceNames})"
      );
    in
      if problems != ""
      then throw "${who}: unsupported node_transport profile: ${problems}"
      else {
        inherit directRoutingDevice;
        # Cilium MTU: 16 bytes under the minimum interface MTU (DP-F16;
        # ./fabric.nix `podMtu`).
        mtu = fabric.podMtu minMtu;
        # the fabric loopback and one link per adjacency
        interfaces = sorted ifaceNames;
        # DP-S1: sources that are true on these links only
        insideRanges = transport.insideRanges or [];
        service = transport.service or null;
        instance = transport.instance or null;
        asn = transport.asn or null;
        inherit (transport) ipv4 ipv6;
      };
}
