# THROWAWAY probe G (2026-11-30, specs/probe-plan.md runs G20, G21):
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
  natRouter = outside: inside: {
    virtualisation.vlans = [1 (lib.toInt (builtins.elemAt (lib.splitString "." inside) 1))];
    networking = {
      firewall.enable = false;
      ifstate.settings.interfaces.eth2 = {
        addresses = ["${inside}/24"];
        link = {
          kind = "physical";
          state = "up";
        };
      };
      nftables = {
        enable = true;
        tables.nat = {
          family = "ip";
          content = ''
            chain post {
              type nat hook postrouting priority srcnat; policy accept;
              oifname "eth1" masquerade
            }
          '';
        };
      };
    };
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
    environment.etc.probe-outside.text = outside;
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
      ynomad = {};
      znat1 = {};
      znat2 = {};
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
        # no endpoint: outbound only, behind NAT
        ynomad.settings = {
          access = "client";
          ipv4 = "192.168.77.31";
          ipv6 = "fd77::31";
        };
      };
    };
  };

  nodes = {
    xmember = host ["192.168.1.21/24"] [] {} false;
    xclient = host ["192.168.1.22/24"] [] {} false;
    xadmin = host ["192.168.1.23/24"] [] {} false;
    # behind znat1 (10.5.0.0/24) at boot; roams to znat2 (10.6.0.0/24)
    ynomad =
      host ["10.5.0.10/24"] [
        {
          to = "0.0.0.0/0";
          via = "10.5.0.1";
        }
      ] {virtualisation.vlans = [5 6];}
      false;
    znat1 = host ["192.168.1.41/24"] [] (natRouter "192.168.1.41" "10.5.0.1") true;
    znat2 = host ["192.168.1.42/24"] [] (natRouter "192.168.1.42" "10.6.0.1") true;
  };
}
