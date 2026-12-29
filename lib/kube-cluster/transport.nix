# The generic node_transport consumer (SPEC.md D58). k3s/rke2 (and this
# shared lib) consume ONLY the neutral `node_transport` export — never
# provider service names or provider-specific exports. This module
# validates the transport profile and derives the Cilium-facing facts.
# Routing is always native: through the node's local FRR on a fabric
# (D72, schemaVersion 1), or over the site's own network (specs/site.md,
# schemaVersion 2, `site` set). MTU = 16 bytes under the minimum
# interface MTU (DP-F16).
#
# Unsupported profiles (empty interface set, directRoutingDevice not
# naming an exported interface, a schemaVersion that does not fit the
# transport the cluster names, a site machine that is no `node`) throw
# at eval.
{lib}: let
  inherit (builtins) attrNames;
  fabric = import ./fabric.nix {inherit lib;};

  minOf = xs: lib.foldl' lib.min 65535 xs;

  sorted = lib.sort builtins.lessThan;
in {
  # A member on the tailnet (specs/tailnet-services.md §5): one link, and
  # no address at evaluation. The rest is a site's native profile.
  tailnet = {
    mtu,
    link,
    insideRanges,
  }: {
    directRoutingDevice = link;
    mtu = fabric.podMtu mtu;
    linkMtu = mtu;
    interfaces = [link];
    inherit insideRanges;
    asn = null;
    ipv4 = null;
    ipv6 = null;
    site = {
      kind = "tailnet";
      role = "node";
      prefix6 = null;
    };
  };

  # Validate one machine's node_transport export and derive the facts.
  # transport: the export value (node_transport subtree), or null.
  resolve = {
    instanceName,
    machineName,
    transport,
    # "fabric": the cluster names `network.fabric`; "site":
    # `network.site`
    expect ? "fabric",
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

      site = transport.site or null;
      problems = lib.concatStringsSep "; " (
        lib.optional (
          expect == "fabric" && (version != 1 || site != null)
        ) "unsupported node_transport schemaVersion ${toString version}${lib.optionalString (site != null) " of a site"} (network.fabric reads version 1, a routed-fabric member's, D58; a cluster on a site names it in network.site)"
        ++ lib.optional (
          expect == "site" && (version != 2 || site == null)
        ) "unsupported node_transport schemaVersion ${toString version} (network.site reads version 2 with `site` set, specs/site.md §4.1; a cluster on a fabric names it in network.fabric)"
        ++ lib.optional (
          expect == "site" && site != null && (site.role or "node") != "node"
        ) "the machine holds the role `${site.role}` of the site, not `node`: every member of a cluster is a node of the site it names (specs/site.md §7)"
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
        asn = transport.asn or null;
        inherit (transport) ipv4 ipv6;
        # null on a fabric; { kind; role; prefix6; } on a site
        inherit site;
      };
}
