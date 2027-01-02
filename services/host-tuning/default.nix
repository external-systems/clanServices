# Host tuning (specs/host-tuning.md; DP-H4): kernel and link settings
# for a machine's own networking, chosen per machine in the inventory.
# No module outside this repo is needed.
#
# What it sets:
#   - sysctls: TCP congestion control, the default qdisc, socket buffer
#     ceilings, unsent-data low water mark, Fast Open, MTU probing, slow
#     start after idle, the receive backlog;
#   - the kernel's preemption mode (`preempt=` and, without a reboot,
#     the scheduler's debugfs switch);
#   - irqbalance; the CPU frequency governor;
#   - per link: receive packet steering over every CPU, UDP GRO
#     forwarding, NIC ring sizes, CAKE egress shaping.
#
# What it never does (DP-H4): change what the Cilium datapath or a guard
# relies on. A qdisc or UDP GRO forwarding on a Cilium device, or a qdisc
# on a link another owner shapes, is an evaluation error. It writes no
# forwarding, reverse-path, redirect or ARP sysctl: those belong to netif
# and the guards.
#
# One instance per machine: the sysctls are global (asserted).
{lib, ...}: let
  inherit (lib) mkOption types;

  linkOptions = {
    options = {
      rps = mkOption {
        type = types.bool;
        default = false;
        description = "Receive packet steering: spread the link's receive processing over every CPU. For a NIC with one receive queue (r8169, single-queue virtio_net). Allowed on a Cilium device.";
      };
      udpGroForwarding = mkOption {
        type = types.bool;
        default = false;
        description = "UDP GRO for forwarded traffic (`rx-udp-gro-forwarding`): batches forwarded UDP flows (QUIC to an edge entry). Refused on a Cilium device.";
      };
      rings = mkOption {
        type = types.nullOr (types.enum ["max"]);
        default = null;
        description = "NIC ring sizes. `max` raises RX and TX rings to the driver's maximum, once (a change resets the link on most drivers).";
      };
      shape = mkOption {
        type = types.nullOr (
          types.submodule {
            options = {
              bandwidth = mkOption {
                type = types.strMatching "[0-9]+(kbit|mbit|gbit)";
                example = "95mbit";
                description = "Egress rate for CAKE, a little below the line rate (for example 95 % of the uplink).";
              };
              nat = mkOption {
                type = types.bool;
                default = false;
                description = "Fairness per inside host behind a masquerade (CAKE `nat`). For a router's WAN link.";
              };
            };
          }
        );
        default = null;
        description = "CAKE egress shaping on this link: low latency under load (no bufferbloat). Refused on a Cilium device and on a link another owner shapes.";
      };
    };
  };
in {
  _class = "clan.service";
  manifest = {
    name = "host-tuning";
    description = "Host networking tuning per machine: congestion control, buffers, preemption, IRQs, governor, per-link RPS, GRO, rings and CAKE; refuses what would touch the Cilium datapath";
    readme = builtins.readFile ./README.md;
    categories = ["System" "Network"];
  };

  roles.default = {
    description = "A machine whose kernel and links get the instance's tuning";
    interface = {
      options = {
        tcp = {
          congestionControl = mkOption {
            type = types.enum ["bbr" "cubic"];
            default = "bbr";
            description = "TCP congestion control for connections the host ends (SSH, the API, etcd, builds). Pods get theirs from Cilium's bandwidth manager.";
          };
          bufferMax = mkOption {
            type = types.ints.positive;
            default = 33554432;
            description = "Per-socket buffer ceiling in bytes (`net.core.{r,w}mem_max`, the max of `net.ipv4.tcp_{r,w}mem`). A ceiling, not an allocation. 1 Gbit/s at 160 ms needs about 20 MB.";
          };
          notSentLowat = mkOption {
            type = types.ints.positive;
            default = 131072;
            description = "Unsent data a socket keeps queued (`tcp_notsent_lowat`): large buffers without added latency.";
          };
          fastOpen = mkOption {
            type = types.bool;
            default = true;
            description = "TCP Fast Open for outgoing and listening sockets that ask for it (`tcp_fastopen = 3`).";
          };
          mtuProbing = mkOption {
            type = types.bool;
            default = true;
            description = "Packetization-layer path MTU probing after a black hole (`tcp_mtu_probing = 1`): host connections over WireGuard survive a path that drops ICMP.";
          };
          slowStartAfterIdle = mkOption {
            type = types.bool;
            default = false;
            description = "Whether an idle connection starts again from a small window.";
          };
        };
        defaultQdisc = mkOption {
          type = types.enum ["fq" "fq_codel"];
          default = "fq";
          description = "The qdisc of new links (`net.core.default_qdisc`). `fq` paces BBR. Cilium sets its own on its devices.";
        };
        netdevMaxBacklog = mkOption {
          type = types.ints.positive;
          default = 16384;
          description = "Packets a CPU queues before the stack takes them (`net.core.netdev_max_backlog`).";
        };
        preempt = mkOption {
          type = types.nullOr (types.enum ["none" "voluntary" "full" "lazy"]);
          default = null;
          description = "The kernel's preemption mode (a PREEMPT_DYNAMIC kernel, NixOS's default). Set at boot (`preempt=`) and at once through the scheduler's debugfs switch. null keeps the kernel's default (`lazy` on Linux 6.18).";
        };
        irqbalance = mkOption {
          type = types.bool;
          default = true;
          description = "Spread device interrupts over the CPUs (irqbalance).";
        };
        cpuGovernor = mkOption {
          type = types.nullOr (types.enum ["performance" "schedutil" "powersave" "ondemand" "conservative"]);
          default = null;
          description = "CPU frequency governor for every CPU. A machine without frequency scaling (most VMs) logs that and stays as it is.";
        };
        links = mkOption {
          type = types.attrsOf (types.submodule linkOptions);
          default = {};
          example = {
            eth0 = {
              rps = true;
              rings = "max";
            };
            wan0.shape.bandwidth = "95mbit";
          };
          description = "Per-link settings, by kernel link name. A link applied when it appears (also after hot-plug).";
        };
      };
    };

    perInstance = {
      settings,
      instanceName,
      ...
    }: {
      nixosModule = {
        config,
        options,
        pkgs,
        utils,
        ...
      }: let
        prefix = "host-tuning-${instanceName}";
        ownerName = prefix;
        hasOwners = options ? clanServices && options.clanServices ? networking && options.clanServices.networking ? owners;
        allOwners = config.clanServices.networking.owners or {};
        owners = lib.filterAttrs (name: owner: name != ownerName && (owner.enable or true)) allOwners;
        regexMatches = regex: name: builtins.match "(${regex}).*" name != null;
        # DP-H4: the Cilium devices of this node (the kube service's qdisc
        # claim names exactly them; read even while the preset is off, so
        # a refusal never depends on it) and every other owner's shaped
        # links
        ciliumDevices = (allOwners.cilium or {}).qdiscs or [];
        isCilium = name: lib.any (regex: regexMatches regex name) ciliumDevices;
        # D310: Cilium's bandwidth manager with BBR (every cluster's profile)
        # writes these at each start of its agent, so another value would
        # hold until then only
        ciliumWrites = {
          "tcp.congestionControl" = settings.tcp.congestionControl == "bbr";
          defaultQdisc = settings.defaultQdisc == "fq";
          "tcp.slowStartAfterIdle" = !settings.tcp.slowStartAfterIdle;
          netdevMaxBacklog = settings.netdevMaxBacklog >= 1000;
        };
        overwritten = lib.attrNames (lib.filterAttrs (_: same: !same) ciliumWrites);
        shapedBy = name: lib.attrNames (lib.filterAttrs (_: owner: lib.any (regex: regexMatches regex name) (owner.qdiscs or [])) owners);
        shaped = lib.attrNames (lib.filterAttrs (_: link: link.shape != null) settings.links);

        linkScript = name: link:
          pkgs.writeShellApplication {
            name = "${prefix}-link-${name}";
            runtimeInputs = [pkgs.ethtool pkgs.iproute2 pkgs.coreutils pkgs.gnugrep pkgs.gawk];
            text =
              ''
                link=${lib.escapeShellArg name}
                if [ ! -e "/sys/class/net/$link" ]; then
                  echo "host-tuning: $link is gone" >&2
                  exit 1
                fi
              ''
              + lib.optionalString link.rps ''
                # every possible CPU, in the kernel's comma-separated
                # 32-bit groups
                cpus=$(nproc --all)
                mask=""
                rest=$cpus
                while [ "$rest" -gt 0 ]; do
                  if [ "$rest" -ge 32 ]; then group=ffffffff; rest=$((rest - 32)); else group=$(printf '%x' $(( (1 << rest) - 1 ))); rest=0; fi
                  if [ -z "$mask" ]; then mask=$group; else mask="$group,$mask"; fi
                done
                for queue in /sys/class/net/"$link"/queues/rx-*/rps_cpus; do
                  echo "$mask" > "$queue"
                done
                echo "host-tuning: $link rps_cpus $mask"
              ''
              + lib.optionalString link.udpGroForwarding ''
                ethtool -K "$link" rx-udp-gro-forwarding on
                echo "host-tuning: $link rx-udp-gro-forwarding on"
              ''
              + lib.optionalString (link.rings == "max") ''
                read -r rx_max tx_max < <(ethtool -g "$link" | awk '/^Pre-set maximums/{m=1} /^Current hardware/{m=0} m && /^RX:/{rx=$2} m && /^TX:/{tx=$2} END{print rx, tx}')
                read -r rx_now tx_now < <(ethtool -g "$link" | awk '/^Current hardware/{c=1} c && /^RX:/{rx=$2} c && /^TX:/{tx=$2} END{print rx, tx}')
                if [ "$rx_max" != "$rx_now" ] || [ "$tx_max" != "$tx_now" ]; then
                  ethtool -G "$link" rx "$rx_max" tx "$tx_max"
                fi
                echo "host-tuning: $link rings rx $rx_max tx $tx_max"
              ''
              + lib.optionalString (link.shape != null) ''
                tc qdisc replace dev "$link" root cake bandwidth ${link.shape.bandwidth}${lib.optionalString link.shape.nat " nat"}
                echo "host-tuning: $link cake ${link.shape.bandwidth}"
              '';
          };

        governorScript = pkgs.writeShellApplication {
          name = "${prefix}-governor";
          runtimeInputs = [pkgs.coreutils pkgs.gnugrep];
          text = ''
            want=${lib.escapeShellArg (toString settings.cpuGovernor)}
            if [ ! -e /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor ]; then
              echo "host-tuning: no CPU frequency scaling on this machine; governor left alone"
              exit 0
            fi
            for cpu in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
              if ! grep -qw -- "$want" "$cpu/scaling_available_governors"; then
                echo "host-tuning: $cpu offers $(cat "$cpu/scaling_available_governors"), not $want" >&2
                exit 1
              fi
              echo "$want" > "$cpu/scaling_governor"
            done
            echo "host-tuning: governor $want"
          '';
        };

        preemptScript = pkgs.writeShellApplication {
          name = "${prefix}-preempt";
          runtimeInputs = [pkgs.coreutils pkgs.gnugrep];
          text = ''
            switch=/sys/kernel/debug/sched/preempt
            if [ ! -e "$switch" ]; then
              echo "host-tuning: $switch is missing: the kernel is not PREEMPT_DYNAMIC" >&2
              exit 1
            fi
            echo ${lib.escapeShellArg (toString settings.preempt)} > "$switch"
            if ! grep -q '(${toString settings.preempt})' "$switch"; then
              echo "host-tuning: the kernel kept $(cat "$switch")" >&2
              exit 1
            fi
            echo "host-tuning: preempt $(cat "$switch")"
          '';
        };

        unitFor = name: link: let
          device = "sys-subsystem-net-devices-${utils.escapeSystemdPath name}.device";
        in {
          description = "host-tuning ${instanceName}: link ${name}";
          # A link present at boot runs from multi-user.target (systemd
          # starts a device's wants only for a device that appears after
          # it starts); a link that appears later runs from its device.
          # No BindsTo: a link that is absent at boot is skipped by the
          # condition and holds up no boot job. No RemainAfterExit: a
          # link that comes back runs the unit again.
          # after netif's apply at boot (a plain ordering: none without
          # netif)
          after = [device "ifstate.service"];
          wantedBy = [device "multi-user.target"];
          unitConfig.ConditionPathExists = "/sys/class/net/${name}";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe (linkScript name link);
          };
        };
      in {
        config = lib.mkMerge [
          (lib.optionalAttrs hasOwners {
            # a shaped link's root qdisc is this instance's: an IfState
            # reapply leaves it (specs/netif.md N6)
            clanServices.networking.owners.${ownerName}.qdiscs = map (name: "^${lib.escapeRegex name}$") shaped;
          })
          {
            assertions =
              lib.mapAttrsToList (name: link: {
                assertion = !(isCilium name && (link.shape != null || link.udpGroForwarding));
                message = "host-tuning/${instanceName}: link '${name}' is a Cilium device: no CAKE and no UDP GRO forwarding on it (DP-H4; Cilium's bandwidth manager owns its qdisc, and its BPF sees the packets)";
              })
              settings.links
              ++ map (name: {
                assertion = shapedBy name == [];
                message = "host-tuning/${instanceName}: link '${name}' is shaped by ${lib.concatStringsSep ", " (shapedBy name)}: one qdisc owner per link (DP-H4)";
              })
              shaped
              ++ [
                {
                  assertion = ciliumDevices == [] || overwritten == [];
                  message = "host-tuning/${instanceName}: Cilium sets ${lib.concatStringsSep ", " overwritten} on a cluster node at each start (bbr, fq, no slow start after idle, a backlog of at least 1000): leave the default (D310)";
                }
              ];

            boot = {
              kernelModules = lib.optional (settings.tcp.congestionControl == "bbr") "tcp_bbr";
              kernelParams = lib.optional (settings.preempt != null) "preempt=${settings.preempt}";
              # plain priority: wins over a module's lib.mkDefault, and a
              # machine's own different value is a conflict to settle
              kernel.sysctl = {
                "net.ipv4.tcp_congestion_control" = settings.tcp.congestionControl;
                "net.core.default_qdisc" = settings.defaultQdisc;
                "net.core.rmem_max" = settings.tcp.bufferMax;
                "net.core.wmem_max" = settings.tcp.bufferMax;
                "net.ipv4.tcp_rmem" = "4096 131072 ${toString settings.tcp.bufferMax}";
                "net.ipv4.tcp_wmem" = "4096 65536 ${toString settings.tcp.bufferMax}";
                "net.ipv4.tcp_notsent_lowat" = settings.tcp.notSentLowat;
                "net.ipv4.tcp_fastopen" =
                  if settings.tcp.fastOpen
                  then 3
                  else 0;
                "net.ipv4.tcp_mtu_probing" =
                  if settings.tcp.mtuProbing
                  then 1
                  else 0;
                "net.ipv4.tcp_slow_start_after_idle" =
                  if settings.tcp.slowStartAfterIdle
                  then 1
                  else 0;
                "net.core.netdev_max_backlog" = settings.netdevMaxBacklog;
              };
            };

            services.irqbalance.enable = settings.irqbalance;

            systemd.services =
              lib.mapAttrs' (name: link: lib.nameValuePair "${prefix}-link-${name}" (unitFor name link)) settings.links
              // lib.optionalAttrs (settings.cpuGovernor != null) {
                "${prefix}-governor" = {
                  description = "host-tuning ${instanceName}: CPU frequency governor";
                  wantedBy = ["multi-user.target"];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    ExecStart = lib.getExe governorScript;
                  };
                };
              }
              // lib.optionalAttrs (settings.preempt != null) {
                "${prefix}-preempt" = {
                  description = "host-tuning ${instanceName}: preemption mode";
                  wantedBy = ["multi-user.target"];
                  after = ["sys-kernel-debug.mount"];
                  requires = ["sys-kernel-debug.mount"];
                  serviceConfig = {
                    Type = "oneshot";
                    RemainAfterExit = true;
                    ExecStart = lib.getExe preemptScript;
                  };
                };
              };
          }
        ];
      };
    };
  };

  # The sysctls are global: one instance per machine.
  perMachine = {
    instances,
    machine,
    ...
  }: {
    nixosModule = {
      assertions = [
        {
          assertion = builtins.length (builtins.attrNames (lib.filterAttrs (_: instance: (instance.roles.default.machines or {}) ? ${machine.name}) instances)) <= 1;
          message = "host-tuning: machine '${machine.name}' is in more than one instance; its sysctls are global";
        }
      ];
    };
  };
}
