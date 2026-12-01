# rke2-data-plane: the shared data-plane suite with the nodes' underlay
# declared through the netif service (specs/netif.md N14: netif proven
# under Cilium Kubernetes and FRR). The former rke2-data-plane-netif was
# folded in (D78): the bare IfState fixture proved no mechanism of its own.
{inputs}: {
  imports = [
    (import ../../../../lib/kube-cluster/tests/vm/data-plane.nix {
      inherit inputs;
      distro = "rke2";
      underlay = "netif";
    })
  ];

  clan.inventory.instances.lan = {
    module.name = "netif";
    module.input = "self";
    roles.default.machines = {
      alpha.settings.links.uplink = {
        interface = "eth1";
        static = {
          ipv4 = ["192.168.1.1/24"];
          ipv6 = ["2001:db8:1::1/64"];
        };
      };
      beta.settings.links.uplink = {
        interface = "eth1";
        static = {
          ipv4 = ["192.168.1.2/24"];
          ipv6 = ["2001:db8:1::2/64"];
        };
      };
      zeta.settings.links.uplink = {
        interface = "eth1";
        static = {
          ipv4 = ["192.168.1.4/24"];
          ipv6 = ["2001:db8:1::4/64"];
        };
      };
    };
  };
}
