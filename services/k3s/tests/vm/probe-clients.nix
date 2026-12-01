# THROWAWAY probe G/M/T (2026-11-30, specs/probe-plan.md runs G21, M, T):
# k3s-data-plane plus three fabric leaves outside the cluster (member,
# client, admin) and a roaming leaf without an endpoint behind two NAT
# routers. Node names sort after `router`, addresses are explicit.
{inputs}: {lib, ...}: let
  host = addresses: routes: extra: withBase: {pkgs, ...}: {
    imports = [
      (import ../../../../tests/ifstate-vm.nix {
        ifstateOverlay = inputs.org-pkgs.overlays.ifstate;
        inherit addresses routes withBase;
      })
      extra
    ];
    virtualisation = {
      cores = 1;
      memorySize = 768;
    };
    environment.systemPackages = [
      pkgs.tcpdump
      pkgs.curl
      pkgs.netcat-openbsd
      pkgs.jq
      pkgs.wireguard-tools
      pkgs.traceroute
    ];
  };
  leaf = n: access: {
    settings = {
      inherit access;
      ipv4 = "192.168.77.${toString n}";
      ipv6 = "fd77::${toString n}";
      endpoint = "192.168.1.${toString n}";
    };
  };
in {
  imports = [
    (import ../../../../lib/kube-cluster/tests/vm/data-plane.nix {
      inherit inputs;
      distro = "k3s";
      underlay = "netif";
      probeG = true;
    })
  ];
  name = lib.mkForce "probe-clients";

  clan.inventory = {
    machines = {
      xmember = {};
      xclient = {};
      xadmin = {};
    };
    instances = {
      lan = {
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
        };
      };
      mesh.roles.leaf.machines = {
        xmember = leaf 21 "member";
        xclient = leaf 22 "client";
        xadmin = leaf 23 "admin";
      };
    };
  };

  nodes = {
    xmember = host ["192.168.1.21/24"] [] {} false;
    xclient = host ["192.168.1.22/24"] [] {} false;
    xadmin = host ["192.168.1.23/24"] [] {} false;
  };
}
