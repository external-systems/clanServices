# routed-fabric: the fabric suite (two spines, three leaves) with every
# machine's underlay declared through the netif service (specs/netif.md
# N14: netif proven under FRR alone, with no Kubernetes on the
# machines), on links netif does not firewall-trust. Round 69 folded the
# bare-IfState variant and `routed-fabric-netif` into this one suite.
{lib, ...}: {
  imports = [./suite.nix];

  clan.inventory.instances.lan = {
    module.name = "netif";
    module.input = "self";
    roles.default.machines =
      lib.mapAttrs (_: address: {
        settings.links.uplink = {
          interface = "eth1";
          static.ipv4 = ["${address}/24"];
        };
      }) {
        spine-b = "192.168.1.5";
        alpha = "192.168.1.1";
        beta = "192.168.1.2";
        gamma = "192.168.1.3";
      }
      // {
        # the border's main-table default (N18: metric 100)
        spine-a.settings.links.uplink = {
          interface = "eth1";
          static.ipv4 = ["192.168.1.4/24"];
          gateway.ipv4 = "192.168.1.254";
        };
      };
  };

  # spine-a's gateway is the upstream peer, which this suite does not
  # boot: the lockout guard (N25) would rightly roll every apply back.
  nodes.spine-a.clanServices.netif.guard.enable = false;
}
