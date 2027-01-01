{
  self,
  inputs,
  lib,
  ...
}: let
  module = lib.modules.importApply ./default.nix {inherit inputs;};
  clanLib = inputs.clan-core.lib;
in rec {
  clan = {
    modules.k3s = module;
    exportInterfaces = {
      # D58/D72: the NEUTRAL node_transport schemaVersion 1 seam that a
      # native transport provider (routed-fabric, or any third-party
      # router) exports. k3s consumes ONLY this export.
      node_transport = ../../lib/node-transport-interface.nix;
      kube_cluster = ../../lib/kube-cluster/kube-cluster-interface.nix;
      tailnet = ../../lib/tailnet-interface.nix;
    };
  };

  perSystem = _: {
    nix-unit.tests.k3s = import ./tests/eval-tests.nix {
      inherit
        lib
        clanLib
        module
        self
        inputs
        ;
      inherit (clan) exportInterfaces;
    };
  };

  clanTests = {
    k3s-single = {
      imports = [./tests/vm/single.nix];
      inherit clan;
    };
    # The join cluster (a server and an agent of two machine classes)
    # on a dual-stack netif underlay, with the FRR failure phases last
    # (D72; the former k3s-frr-failure).
    k3s-join = {
      imports = [(import ./tests/vm/join.nix {inherit lib inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # A cluster on the clan's tailnet (specs/tailnet-services.md §5):
    # addresses found at run time, and a tailnet machine that is no member.
    k3s-tailnet-join = {
      imports = [(import ./tests/vm/tailnet-join.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Its guards under attack (§8).
    k3s-tailnet-hostile = {
      imports = [(import ./tests/vm/tailnet-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Cilium's HTTP and DNS rules on it (DP-K27).
    k3s-tailnet-l7 = {
      imports = [./tests/vm/tailnet-l7.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Three servers, the third added later, the first lost.
    k3s-tailnet-ha = {
      imports = [(import ./tests/vm/tailnet-ha.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Public addresses: an entry spreads them over the nodes (§6).
    k3s-tailnet-entry = {
      imports = [(import ./tests/vm/tailnet-entry.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The same with nodes that are entries, and the addresses move.
    k3s-tailnet-entry-node = {
      imports = [(import ./tests/vm/tailnet-entry-node.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # `floating-ip` tells the entries who holds the addresses.
    k3s-tailnet-floating-ip = {
      imports = [(import ./tests/vm/tailnet-floating-ip.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge floating-ip headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The pool of the tailnet's people (D302).
    k3s-tailnet-private = {
      imports = [(import ./tests/vm/tailnet-private.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # Workers made from an image come and go, and nobody is told (§9).
    k3s-tailnet-elastic = {
      imports = [(import ./tests/vm/tailnet-elastic.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A worker that boots the image file itself.
    k3s-tailnet-elastic-image = let
      suite =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    in {
      imports = [
        (import ./tests/vm/tailnet-elastic-image.nix {
          inherit lib;
          imageModule = inputs.org-pkgs.nixosModules.hcloud-image-build;
          configurationsOf = args:
            (inputs.clan-core.lib.clan (suite
              // args
              // {
                self = {};
                inventory = args.inventory // {meta = args.inventory.meta // {name = "suite";};};
                machines = lib.mapAttrs (_: _: {nixpkgs.hostPlatform = "x86_64-linux";}) args.inventory.machines;
              }))
            .config
            .nixosConfigurations;
        })
      ];
      clan = suite;
    };
    # Their tunnel under attack (§8).
    k3s-tailnet-entry-hostile = {
      imports = [(import ./tests/vm/tailnet-entry-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # The same for a machine that is an entry and a node.
    k3s-tailnet-entry-node-hostile = {
      imports = [(import ./tests/vm/tailnet-entry-node-hostile.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) edge headscale netif;};
          inherit (self.lib) exportInterfaces;
        };
    };
    # A cluster on a `lan` site (specs/site.md §9): three nodes on one
    # dual-stack LAN, pods routed natively between them with no tunnel,
    # no fabric and no routing daemon; a machine of the LAN that is no
    # node.
    k3s-native-lan = {
      imports = [(import ./tests/vm/native-lan.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # A cluster on an `hcloud` site (specs/site.md §9): three servers on
    # a stand-in for a cloud provider's networks (a routed private
    # network with a source check, a public /64 per node), every node
    # with the pod blocks it wrote itself.
    k3s-native-hcloud = {
      imports = [(import ./tests/vm/native-hcloud.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # TopoLVM (specs/topolvm.md §8): `lvmd` on the host, thick and thin
    # device classes, capacity, expansion, snapshots and clones, on
    # three nodes of a `lan` site. A cluster scores nodes by free space
    # in one way (D175), so there are two suites of one body: the
    # scheduler's `StorageCapacityScoring` gate, and the TopoLVM
    # scheduler with the pod webhook and its clan vars certificate.
    k3s-topolvm = {
      imports = [./tests/vm/topolvm.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    k3s-topolvm-extender = {
      imports = [./tests/vm/topolvm-extender.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # The guards of a cluster on a site under attack (specs/site.md §6,
    # §9): a machine of the same LAN that is no member, forging
    # addresses (`lan`); the internet at the nodes' public addresses and
    # at the pods' public IPv6 addresses, a server of the private
    # network that is no node, and the host policy in audit and enforce
    # mode (`hcloud`).
    k3s-native-hostile-lan = {
      imports = [(import ./tests/vm/native-hostile-lan.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    k3s-native-hostile-hcloud = {
      imports = [(import ./tests/vm/native-hostile-hcloud.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # The `edge` service on an `hcloud` site, without a fabric
    # (specs/site.md §10 step 5): three servers that are border and
    # backend at once, the floating addresses moved by `floating-ip`
    # against the mock provider. One suite per entry kind (D172).
    k3s-native-edge = {
      imports = [(import ./tests/vm/native-edge.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site edge floating-ip;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              edge = ../edge/edge-interface.nix;
              floating_ip = ../floating-ip/floating-ip-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # The same with `spread = "local-first"` (D251).
    k3s-native-edge-local-first = {
      imports = [(import ./tests/vm/native-edge-local-first.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site edge floating-ip;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              edge = ../edge/edge-interface.nix;
              floating_ip = ../floating-ip/floating-ip-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # Two clusters on two sites, linked by their gateways (specs/site.md
    # §5, §9, §10 step 6): an `hcloud` site whose holder is named by a
    # Lease, a `lan` site with one gateway, one WireGuard link, IPv4.
    site-gateway = {
      imports = [(import ./tests/vm/site-gateway.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site floating-ip;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              floating_ip = ../floating-ip/floating-ip-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    k3s-native-edge-local = {
      imports = [(import ./tests/vm/native-edge-local.nix {inherit lib;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif site edge floating-ip;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              edge = ../edge/edge-interface.nix;
              floating_ip = ../floating-ip/floating-ip-interface.nix;
              site_gateway = ../../lib/site-gateway-interface.nix;
            };
        };
    };
    # Hostile actors against the cluster: an outsider on the node LAN
    # and on a Cilium device LAN, fabric leaves outside the cluster
    # (client, member, admin), a pod, a local user, a cluster admin;
    # and the host services: a member that scrapes, pods that push to a
    # member and to a node (specs/kube.md, specs/host-services.md).
    # Every verdict has a positive control.
    # A Cilium patch upgrade under load, one node at a time, through the
    # proposed cilium.version (round 6).
    k3s-cilium-upgrade = {
      imports = [./tests/vm/upgrade.nix];
      inherit clan;
    };
    k3s-hostile = {
      imports = [./tests/vm/hostile.nix];
      inherit clan;
    };
    # Edge ECMP on the service code: a floating entry on two borders,
    # spread over the backends (specs/edge-ecmp.md).
    k3s-edge = {
      imports = [./tests/vm/edge.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif edge;};
          exportInterfaces =
            clan.exportInterfaces
            // {
              netif = ../netif/netif-interface.nix;
              edge = ../edge/edge-interface.nix;
            };
        };
    };
    k3s-ha = {
      imports = [./tests/vm/ha.nix];
      inherit clan;
    };
    # The state beacon and the init decider (D78): the same three
    # servers as k3s-ha; a wiped init server refuses, then rejoins.
    k3s-decider = {
      imports = [./tests/vm/decider.nix];
      inherit clan;
    };
    # The nodes' underlay is a netif link (the data-plane-netif suite
    # was folded in, D78).
    k3s-data-plane = {
      imports = [(import ./tests/vm/data-plane.nix {inherit inputs;})];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # A single-node cluster that exists in one mode of its machine (N4, U2).
    k3s-modes = {
      imports = [./tests/vm/modes.nix];
      clan =
        clan
        // {
          modules = clan.modules // {inherit (self.clan.modules) netif modes;};
          exportInterfaces = clan.exportInterfaces // {netif = ../netif/netif-interface.nix;};
        };
    };
    # ClusterMesh on three clusters: selective peers,
    # placement, ETP Local, Hubble (the former k3s-clustermesh
    # folded in).
    k3s-clustermesh-selective = {
      imports = [./tests/vm/clustermesh-selective.nix];
      inherit clan;
    };
  };
}
