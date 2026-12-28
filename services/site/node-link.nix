# IPv6 between the nodes of an `hcloud` site (specs/site.md §4.3, D259).
#
# The provider's private network carries IPv4 only, and a node's IPv6
# address and its pods' are public: on the public card the internet can
# claim to be any of them, so nothing from a node is taken there (D232).
# So IPv6 between nodes, and only that, travels in WireGuard over the
# private network: one link per node, with every other node as a peer.
#
#   - What a peer may send and be sent (its AllowedIPs) is its node
#     address and its IPv6 pod block, nothing else. The key is the proof
#     of the sender that the public card cannot give.
#   - IPv4 stays on the private network, with no tunnel.
#   - No daemon and no holder: the nodes are known at evaluation.
#   - The link carries the node's own public address too, so the kernel
#     picks it as the source toward another node.
#
# It is no Cilium device: the kernel forwards there, as on a gateway's
# link (./gateway.nix), and the kube services' firewall matrix judges it.
{
  clanLib,
  lib,
  ifstateOverlay,
}: let
  wireguard = import ../../lib/wireguard.nix;
  # the underlay is always the private network's IPv4: 20 (IPv4), 8
  # (UDP) and 32 (WireGuard)
  overhead = 60;
  floorMtu = 1296;
  # below the first port of a gateway's links (51820)
  port = 51819;
  # An interface name holds 15 characters.
  linkName = instanceName: "sn-${builtins.substring 0 8 (builtins.hashString "sha256" instanceName)}";
  keyGenerator = instanceName: "site-node-${instanceName}-key";
  rangesOf = node: ["${node.ipv6}/128" node.block6];
in {
  inherit port linkName keyGenerator;

  # nodes: { <machine> = { ipv4; ipv6; block6; mtu; }; }, every node of
  # the site with usable facts. null without another node.
  view = {
    instanceName,
    machineName,
    nodes,
  }: let
    peers = removeAttrs nodes [machineName];
  in
    if !(nodes ? ${machineName}) || peers == {}
    then null
    else {
      name = linkName instanceName;
      inherit port peers;
      # what lies behind the link: the other nodes and their IPv6 pods
      ranges = lib.concatMap rangesOf (lib.attrValues peers);
      own = nodes.${machineName};
      # one MTU for the site: the smallest private card's
      mtu = lib.max floorMtu (lib.foldl' lib.min 65535 (map (node: node.mtu) (lib.attrValues nodes)) - overhead);
    };

  nixosModule = {
    instanceName,
    link,
  }: {
    config,
    lib,
    pkgs,
    ...
  }: let
    generator = keyGenerator instanceName;
    publicKeyOf = peer:
      lib.trim (clanLib.getPublicValue {
        inherit generator;
        machine = peer;
        file = "publickey";
        flake = config.clan.core.settings.directory;
        default = throw "site/${instanceName}: missing public key of the node '${peer}' (${generator}); run: clan vars generate ${peer} --generator ${generator}";
      });
  in {
    imports = [(import ../../lib/ifstate.nix {inherit ifstateOverlay;})];

    config = lib.mkIf (link != null) {
      clan.core.vars.generators.${generator} = wireguard.keyPairGenerator pkgs;

      networking.ifstate.settings = {
        interfaces.${link.name} = {
          addresses = ["${link.own.ipv6}/128"];
          link = {
            kind = "wireguard";
            state = "up";
            inherit (link) mtu;
          };
          sysctl = wireguard.linkSysctl;
          wireguard = {
            private_key = "!include ${config.clan.core.vars.generators.${generator}.files.privatekey.path}";
            listen_port = link.port;
            peers =
              lib.mapAttrs' (peer: node:
                lib.nameValuePair (publicKeyOf peer) {
                  allowedips = rangesOf node;
                  endpoint = "${node.ipv4}:${toString link.port}";
                })
              link.peers;
          };
        };
        routing.routes = lib.concatMap (node:
          map (range: {
            to = range;
            dev = link.name;
          }) (rangesOf node)) (lib.attrValues link.peers);
      };

      environment.systemPackages = [pkgs.wireguard-tools];
    };
  };
}
