# host-tuning (specs/host-tuning.md; DP-H4): what the settings render,
# and the refusals that keep the Cilium datapath and the other qdisc
# owners whole. The registry is the real one (lib/ownership.nix); a
# kube node's Cilium claim is set the way the kube service sets it.
{
  module,
  clanLib,
  lib,
  ...
}: let
  machine = {nixpkgs.hostPlatform = "x86_64-linux";};
  # a kube node: the registry, and Cilium's claim on its devices
  kubeNode = {
    imports = [machine ../../../lib/ownership.nix];
    clanServices.networking.owners.cilium = {
      enable = true;
      qdiscs = ["^eth1$" "^rf"];
    };
  };
  fleetOf = machines: instances:
    (clanLib.clan {
      self = {};
      directory = ./.;
      inherit machines;
      modules.host-tuning = module;
      inventory.instances = instances;
    }).config.nixosConfigurations;
  instance = machines: {
    module = {
      name = "host-tuning";
      input = "self";
    };
    roles.default.machines = machines;
  };
  base =
    fleetOf {
      plain = machine;
      node = kubeNode;
    } {
      tuning = instance {
        plain = {};
        node.settings = {
          preempt = "none";
          cpuGovernor = "performance";
          links = {
            eth1.rps = true;
            up0 = {
              udpGroForwarding = true;
              rings = "max";
              shape = {
                bandwidth = "95mbit";
                nat = true;
              };
            };
          };
        };
      };
    };
  plain = base.plain.config;
  node = base.node.config;
  # the fixtures declare no root file system and no boot loader
  bare = ["does not specify your root file system" "to make the system bootable"];
  failedOf = config: lib.filter (message: !lib.any (pattern: lib.hasInfix pattern message) bare) (map (a: a.message) (lib.filter (a: !a.assertion) config.assertions));
  # the node with other link settings: the assertion messages that fire
  refusedWith = links:
    failedOf
    (fleetOf {node = kubeNode;} {tuning = instance {node.settings.links = links;};}).node.config;
  inherit (lib) hasInfix;
in {
  # The defaults: BBR and fq, 32 MB ceilings, Fast Open, MTU probing,
  # no slow start after idle, irqbalance; no preempt, no governor unit
  test_defaults = {
    expr = {
      inherit
        (plain.boot.kernel.sysctl)
        "net.ipv4.tcp_congestion_control"
        "net.core.default_qdisc"
        "net.core.rmem_max"
        "net.ipv4.tcp_rmem"
        "net.ipv4.tcp_notsent_lowat"
        "net.ipv4.tcp_fastopen"
        "net.ipv4.tcp_mtu_probing"
        "net.ipv4.tcp_slow_start_after_idle"
        "net.core.netdev_max_backlog"
        ;
      bbrModule = lib.elem "tcp_bbr" plain.boot.kernelModules;
      irqbalance = plain.services.irqbalance.enable;
      preempt = lib.filter (lib.hasPrefix "preempt=") plain.boot.kernelParams;
      units = lib.filter (lib.hasPrefix "host-tuning-") (lib.attrNames plain.systemd.services);
    };
    expected = {
      "net.ipv4.tcp_congestion_control" = "bbr";
      "net.core.default_qdisc" = "fq";
      "net.core.rmem_max" = 33554432;
      "net.ipv4.tcp_rmem" = "4096 131072 33554432";
      "net.ipv4.tcp_notsent_lowat" = 131072;
      "net.ipv4.tcp_fastopen" = 3;
      "net.ipv4.tcp_mtu_probing" = 1;
      "net.ipv4.tcp_slow_start_after_idle" = 0;
      "net.core.netdev_max_backlog" = 16384;
      bbrModule = true;
      irqbalance = true;
      preempt = [];
      units = [];
    };
  };

  # preempt at boot and at once; the governor; one unit per link, run at
  # boot when the link is there and by its device when it appears
  test_nodeUnits = {
    expr = {
      preempt = lib.filter (lib.hasPrefix "preempt=") node.boot.kernelParams;
      units = lib.filter (lib.hasPrefix "host-tuning-") (lib.attrNames node.systemd.services);
      inherit (node.systemd.services.host-tuning-tuning-link-up0) after;
      condition = node.systemd.services.host-tuning-tuning-link-up0.unitConfig.ConditionPathExists;
      wantedBy = node.systemd.services.host-tuning-tuning-link-up0.wantedBy;
    };
    expected = {
      preempt = ["preempt=none"];
      units = [
        "host-tuning-tuning-governor"
        "host-tuning-tuning-link-eth1"
        "host-tuning-tuning-link-up0"
        "host-tuning-tuning-preempt"
      ];
      after = ["sys-subsystem-net-devices-up0.device" "ifstate.service"];
      condition = "/sys/class/net/up0";
      wantedBy = ["sys-subsystem-net-devices-up0.device" "multi-user.target"];
    };
  };

  # A shaped link is claimed in the registry, so an IfState reapply
  # leaves its qdisc (N6); RPS on a Cilium device is allowed
  test_claimAndRpsOnCilium = {
    expr = {
      claim = node.clanServices.networking.owners.host-tuning-tuning.qdiscs;
      failed = failedOf node;
    };
    expected = {
      claim = ["^up0$"];
      failed = [];
    };
  };

  # DP-H4: no CAKE and no UDP GRO forwarding on a Cilium device
  test_refusedOnCiliumDevice = {
    expr = {
      shape = lib.any (hasInfix "link 'eth1' is a Cilium device") (refusedWith {eth1.shape.bandwidth = "1gbit";});
      gro = lib.any (hasInfix "link 'rf9' is a Cilium device") (refusedWith {rf9.udpGroForwarding = true;});
      rps = refusedWith {eth1.rps = true;};
    };
    expected = {
      shape = true;
      gro = true;
      rps = [];
    };
  };

  # D310: on a cluster node Cilium writes these itself at each start; a
  # machine without Cilium takes them
  test_refusedWhatCiliumWrites = let
    settings = {
      tcp = {
        congestionControl = "cubic";
        slowStartAfterIdle = true;
      };
      defaultQdisc = "fq_codel";
      netdevMaxBacklog = 500;
    };
    both =
      fleetOf {
        plain = machine;
        node = kubeNode;
      } {
        tuning = instance {
          plain = {inherit settings;};
          node = {inherit settings;};
        };
      };
  in {
    expr = {
      node = lib.any (hasInfix "Cilium sets defaultQdisc, netdevMaxBacklog, tcp.congestionControl, tcp.slowStartAfterIdle on a cluster node") (failedOf both.node.config);
      plain = failedOf both.plain.config;
    };
    expected = {
      node = true;
      plain = [];
    };
  };

  # DP-H4: one qdisc owner per link
  test_refusedOnOwnedQdisc = {
    expr = lib.any (hasInfix "link 'wan9' is shaped by shaper") (
      failedOf
      (fleetOf {
          node = {
            imports = [kubeNode];
            clanServices.networking.owners.shaper.qdiscs = ["^wan9$"];
          };
        } {
          tuning = instance {node.settings.links.wan9.shape.bandwidth = "50mbit";};
        }).node.config
    );
    expected = true;
  };

  # The sysctls are global: one instance per machine
  test_oneInstancePerMachine = {
    expr = lib.any (hasInfix "more than one instance") (
      failedOf
      (fleetOf {plain = machine;} {
        one = instance {plain = {};};
        two = instance {plain = {};};
      }).plain.config
    );
    expected = true;
  };

  # Plain priority: a module's lib.mkDefault loses without a conflict
  test_winsOverMkDefault = {
    expr =
      (fleetOf {
        plain = {
          imports = [machine];
          boot.kernel.sysctl."net.ipv4.tcp_congestion_control" = lib.mkDefault "cubic";
        };
      } {tuning = instance {plain = {};};}).plain.config.boot.kernel.sysctl."net.ipv4.tcp_congestion_control";
    expected = "bbr";
  };

  # A bandwidth CAKE does not read is refused by the type
  test_bandwidthType = {
    expr =
      (builtins.tryEval
        (fleetOf {plain = machine;} {tuning = instance {plain.settings.links.eth0.shape.bandwidth = "fast";};}).plain.config.systemd.services.host-tuning-tuning-link-eth0.serviceConfig.ExecStart).success;
    expected = false;
  };

  test_configClean = (import ../../../tests/config-clean.nix {inherit lib;}) [plain node];
}
