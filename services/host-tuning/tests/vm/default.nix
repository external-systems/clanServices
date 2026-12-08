# host-tuning (specs/host-tuning.md; DP-H4): the settings reach the
# kernel and the links; a shaped link keeps its CAKE through an IfState
# reapply; a link that appears later is tuned.
#
#   tuned  netif (eth1 static) and every setting: preempt none, a
#          governor, 16 MiB buffers; eth1: RPS, UDP GRO forwarding, max
#          rings, CAKE at 40 Mbit; hot0 (a dummy added by the test): RPS
#   peer   netif (eth1 static), the defaults; the iperf3 server; the
#          control of the reapply verdict (an unclaimed CAKE)
#
# Node order gives the test driver's addresses 192.168.1.1 and .2.
_: {
  name = "host-tuning";

  clan = {
    directory = ./.;
    test.useContainers = false;
    inventory = {
      machines = {
        tuned = {};
        peer = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            tuned.settings.links.uplink = {
              interface = "eth1";
              static.ipv4 = ["192.168.1.1/24"];
            };
            peer.settings.links.uplink = {
              interface = "eth1";
              static.ipv4 = ["192.168.1.2/24"];
            };
          };
        };
        tuning = {
          module.name = "host-tuning";
          module.input = "self";
          roles.default.machines = {
            peer = {};
            tuned.settings = {
              preempt = "none";
              cpuGovernor = "performance";
              tcp.bufferMax = 16777216;
              links = {
                eth1 = {
                  rps = true;
                  udpGroForwarding = true;
                  rings = "max";
                  shape.bandwidth = "40mbit";
                };
                hot0.rps = true;
              };
            };
          };
        };
      };
    };
  };

  nodes = let
    common = {pkgs, ...}: {
      virtualisation.cores = 2;
      environment.systemPackages = [pkgs.iperf3 pkgs.ethtool pkgs.iproute2 pkgs.jq];
    };
  in {
    tuned = common;
    peer = {pkgs, ...}: {
      imports = [common];
      networking.firewall.allowedTCPPorts = [5201];
      systemd.services.iperf3 = {
        wantedBy = ["multi-user.target"];
        serviceConfig.ExecStart = "${pkgs.iperf3}/bin/iperf3 -s";
      };
    };
  };

  testScript = ''
    import json

    UNIT = "host-tuning-tuning-link-eth1.service"

    def rate(machine, target, seconds=5):
        """Mbit/s of one iperf3 TCP run, and the congestion control the
        sender used."""
        out = json.loads(machine.succeed(f"iperf3 -J -c {target} -t {seconds}", timeout=120))
        return round(out["end"]["sum_received"]["bits_per_second"] / 1e6, 1), out["end"].get("sender_tcp_congestion", "?")

    def ran(unit):
        """A shell test: the oneshot ran to the end and exited 0."""
        return f"systemctl show -P Result {unit} | grep '^success$' >/dev/null && test \"$(systemctl show -P ExecMainStatus {unit})\" = 0 && test \"$(systemctl show -P ExecMainExitTimestampMonotonic {unit})\" != 0"

    def cake(machine, link="eth1"):
        return machine.succeed(f"tc qdisc show dev {link} root").strip()

    with state_dump_on_failure([tuned, peer]):
        with subtest("the machines come up and the tuning units run"):
            start_all()
            for machine in (tuned, peer):
                machine.wait_for_unit("multi-user.target", timeout=600)
                machine.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=300)
            tuned.wait_until_succeeds(ran(UNIT), timeout=120)
            tuned.wait_for_unit("host-tuning-tuning-preempt.service", timeout=120)
            tuned.wait_for_unit("host-tuning-tuning-governor.service", timeout=120)
            peer.wait_for_unit("iperf3.service", timeout=120)
            tuned.wait_until_succeeds("ping -c1 -W1 192.168.1.2", timeout=120)
            observe("tuned: the link unit's log", tuned, f"journalctl -u {UNIT} -o cat --no-pager")
            print("HOST_TUNING_UP_OK")

        with subtest("the kernel takes the settings"):
            want = {
                "net.ipv4.tcp_congestion_control": "bbr",
                "net.core.default_qdisc": "fq",
                "net.core.rmem_max": "16777216",
                "net.core.wmem_max": "16777216",
                "net.ipv4.tcp_rmem": "4096\t131072\t16777216",
                "net.ipv4.tcp_notsent_lowat": "131072",
                "net.ipv4.tcp_fastopen": "3",
                "net.ipv4.tcp_mtu_probing": "1",
                "net.ipv4.tcp_slow_start_after_idle": "0",
                "net.core.netdev_max_backlog": "16384",
            }
            got = {key: tuned.succeed(f"sysctl -n {key}").strip() for key in want}
            fact("HT01 every sysctl has the setting's value", got == want, f"{got}")
            preempt = tuned.succeed("cat /sys/kernel/debug/sched/preempt").strip()
            cmdline = tuned.succeed("cat /proc/cmdline")
            fact("HT02 the kernel runs preempt none, from boot and at once", "(none)" in preempt and "preempt=none" in cmdline, f"{preempt!r}")
            governor = tuned.succeed("journalctl -u host-tuning-tuning-governor -o cat --no-pager").strip()
            fact("HT03 without frequency scaling the governor unit says so and succeeds", "no CPU frequency scaling" in governor, governor)
            failed = tuned.succeed("systemctl list-units --failed --no-legend --plain | grep -E 'host-tuning|irqbalance' || true").strip()
            fact("HT04 no tuning unit and no irqbalance failed", failed == "", failed)
            print("HOST_TUNING_KERNEL_OK")

        with subtest("the link takes RPS, UDP GRO forwarding, rings and CAKE"):
            rps = tuned.succeed("cat /sys/class/net/eth1/queues/rx-0/rps_cpus").strip()
            fact("HT05 eth1 steers receive processing over both CPUs", int(rps.replace(",", ""), 16) == 3, rps)
            gro = tuned.succeed("ethtool -k eth1 | grep rx-udp-gro-forwarding").strip()
            fact("HT06 eth1 forwards UDP with GRO", gro.startswith("rx-udp-gro-forwarding: on"), gro)
            rings = tuned.succeed("ethtool -g eth1").strip()
            fact("HT07 the ring unit ran (rings at the driver's maximum or the driver's fixed size)", "host-tuning: eth1 rings" in tuned.succeed(f"journalctl -u {UNIT} -o cat --no-pager"), rings)
            fact("HT08 eth1's root qdisc is CAKE at 40 Mbit", "cake" in cake(tuned) and "40Mbit" in cake(tuned), cake(tuned))
            print("HOST_TUNING_LINK_OK")

        with subtest("CAKE shapes the egress, BBR sends"):
            shaped, algorithm = rate(tuned, "192.168.1.2")
            fact("HT09 a TCP upload is held near the 40 Mbit rate", 20 <= shaped <= 44, f"{shaped} Mbit/s")
            fact("HT10 the host's TCP sends with BBR", algorithm == "bbr", algorithm)
            tuned.succeed("tc qdisc del dev eth1 root")
            free, _ = rate(tuned, "192.168.1.2")
            tuned.succeed(f"systemctl restart {UNIT}")
            fact("HT09 without CAKE the same upload runs faster than the shaped rate", free > shaped * 1.5, f"{free} Mbit/s without, {shaped} with")
            fact("HT11 a restart of the link unit puts CAKE back", "cake" in cake(tuned), cake(tuned))
            print("HOST_TUNING_SHAPE_OK")

        with subtest("an IfState reapply leaves the claimed CAKE and the link settings (N6)"):
            tuned.succeed("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")
            tuned.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            after = cake(tuned)
            verdict("HT20 an IfState reapply does not take the shaped link's CAKE", "cake" in after and "40Mbit" in after, after)
            rps = tuned.succeed("cat /sys/class/net/eth1/queues/rx-0/rps_cpus").strip()
            gro = tuned.succeed("ethtool -k eth1 | grep rx-udp-gro-forwarding").strip()
            fact("HT12 RPS and UDP GRO forwarding stay after the reapply", int(rps.replace(",", ""), 16) == 3 and gro.startswith("rx-udp-gro-forwarding: on"), f"{rps} {gro}")
            # the control: the same reapply clears CAKE on a declared link
            # that nobody claims
            peer.succeed("tc qdisc replace dev eth1 root cake bandwidth 40mbit")
            before = cake(peer)
            peer.succeed("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")
            peer.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)
            control("HT20 the same reapply clears an unclaimed CAKE on the peer's declared link", "cake" in before and "cake" not in cake(peer), f"before: {before}; after: {cake(peer)}")
            print("HOST_TUNING_REAPPLY_OK")

        with subtest("a link that appears later is tuned"):
            tuned.succeed("ip link add hot0 type dummy && ip link set hot0 up")
            tuned.wait_until_succeeds(ran("host-tuning-tuning-link-hot0.service"), timeout=60)
            rps = tuned.succeed("cat /sys/class/net/hot0/queues/rx-0/rps_cpus").strip()
            fact("HT13 the hot-plugged link steers over both CPUs", int(rps.replace(",", ""), 16) == 3, rps)
            print("HOST_TUNING_HOTPLUG_OK")

        hostile_finish()
    print("HOST_TUNING_OK")
  '';
}
