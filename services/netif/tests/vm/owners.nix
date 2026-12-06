# netif-owners (specs/netif.md N6, N7, N11, N22, N23, N37; phases P1
# and P7). One boot proves that IfState reapplies leave every foreign
# owner alone: containers, Tailscale, iwd and a VM host's guest ports.
#
#   headscale  an offline Headscale (tests/headscale-vm.nix)
#   host       netif (eth1 static, untrusted), Docker and rootful Podman,
#              Tailscale, iwd on a mac80211_hwsim radio whose access
#              point lives in a foreign netns
#   peer       a netif machine on all three VLANs: the containers' and
#              the bridges' far end, and a Tailscale peer
#   vmhost     a VM host's bridges:
#                br0 (member nic2, found by MAC; guest ports) ── vlan 2 ── peer
#                br1 (member: VLAN 100 on eth3)               ── vlan 3 ── peer (VLAN 100)
#                br2 (no member, explicit MAC)
#
# Docker and the VM bridges are on two machines: Docker's FORWARD policy
# drops bridged frames once br_netfilter is loaded, which is Docker's
# trait, not netif's. Guests are simulated: a veth into a named
# namespace, a tap device and dummy links, attached to the bridges by
# hand the way a hypervisor does.
#
# Node order (headscale, host, peer, vmhost) gives the test driver's
# addresses 192.168.<vlan>.1 to .4; the static uplinks use the same.
_: let
  noopHelper = import ../../../../tests/ifstate-noop.nix;
  headscale = import ../../../../tests/headscale-vm.nix {};
  # QEMU's deterministic MAC for VLAN 2 on node 4 (vmhost).
  hostMac = "52:54:00:12:02:04";
  explicitMac = "02:00:00:00:00:22";
in {
  name = "netif-owners";

  clan = {
    directory = ./.;
    test.useContainers = false;

    inventory = {
      machines = {
        headscale = {};
        host = {};
        peer = {};
        vmhost = {};
      };
      instances = {
        lan = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            host.settings.links.uplink = {
              interface = "eth1";
              static.ipv4 = ["192.168.1.2/24"];
            };
            peer.settings.links.uplink = {
              interface = "eth1";
              static.ipv4 = ["192.168.1.3/24"];
            };
            vmhost.settings.links.uplink = {
              interface = "eth1";
              static.ipv4 = ["192.168.1.4/24"];
            };
          };
        };
        guests = {
          module.name = "netif";
          module.input = "self";
          # the guest segments never carry a default route (N21)
          roles.default.settings.defaultRoute.ipv6 = false;
          roles.default.machines = {
            vmhost.settings.links = {
              nic2.match.mac = hostMac;
              br0 = {
                bridge = {
                  members = ["nic2"];
                  guestPorts = true;
                };
                static.ipv4 = ["192.168.2.1/24"];
              };
              trunk.interface = "eth3";
              v100.vlan = {
                id = 100;
                parent = "trunk";
              };
              br1 = {
                bridge.members = ["v100"];
                static.ipv4 = ["192.168.3.1/24"];
              };
              br2 = {
                kind = "bridge";
                mac = explicitMac;
              };
            };
            peer.settings.links = {
              p2 = {
                interface = "eth2";
                static.ipv4 = ["192.168.2.2/24"];
              };
              ptrunk.interface = "eth3";
              pv100 = {
                vlan = {
                  id = 100;
                  parent = "ptrunk";
                };
                static.ipv4 = ["192.168.3.2/24"];
              };
            };
          };
        };
      };
    };
  };

  nodes = {
    headscale = {
      imports = [headscale.server];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
      };
      networking.firewall.enable = false;
    };

    host = {
      lib,
      pkgs,
      ...
    }: let
      hostapdConf = ssid: channel:
        pkgs.writeText "hostapd-${ssid}.conf" ''
          interface=PLACEHOLDER
          driver=nl80211
          ssid=${ssid}
          hw_mode=g
          channel=${toString channel}
          wpa=2
          wpa_key_mgmt=WPA-PSK
          rsn_pairwise=CCMP
          wpa_passphrase=${ssid}-secret
        '';
      # The access point's radio moves into netns "ap", a namespace
      # IfState must not delete; only the client radio stays visible.
      apSetup = pkgs.writeShellScript "ap-setup" ''
        set -eux
        export PATH=${lib.makeBinPath (with pkgs; [iproute2 iw hostapd dnsmasq coreutils gnugrep gnused])}:$PATH
        for _ in $(seq 100); do [ -e /sys/class/ieee80211/phy1 ] && break; sleep 0.1; done
        ip netns add ap
        iw phy phy0 set netns name ap
        ip netns exec ap ip link set lo up
        ap=$(ip netns exec ap iw dev | grep -m1 -o 'wlan[0-9]*')
        ip netns exec ap ip addr add 192.168.77.1/24 dev "$ap"
        ip netns exec ap ip link set "$ap" up
        sed "s/^interface=.*/interface=$ap/" ${hostapdConf "cafe" 1} > /run/hostapd-cafe.conf
        ip netns exec ap hostapd -B -P /run/hostapd-cafe.pid /run/hostapd-cafe.conf
        ip netns exec ap dnsmasq --pid-file=/run/dnsmasq-ap.pid --interface="$ap" \
          --bind-interfaces --dhcp-range=192.168.77.50,192.168.77.99,1h --dhcp-leasefile=/run/dnsmasq-ap.leases --no-resolv --no-hosts
      '';
    in {
      imports = [headscale.client];
      virtualisation = {
        cores = 2;
        memorySize = 3584;
        diskSize = 4096;
        docker.enable = true;
        podman.enable = true;
      };
      boot = {
        kernelModules = ["mac80211_hwsim"];
        extraModprobeConfig = "options mac80211_hwsim radios=2";
      };
      environment = {
        systemPackages = with pkgs; [
          iw
          jq
          yq-go
        ];
        # The image is in the store: the test has no network.
        etc."netif-test/image".source = pkgs.dockerTools.buildImage {
          name = "probe";
          tag = "latest";
          copyToRoot = [pkgs.busybox];
          config.Cmd = [
            "/bin/sleep"
            "100000"
          ];
        };
      };
      networking = {
        # qemu-vm switches wireless off with mkVMOverride. The iwd
        # preset renders iwd's settings for the mode (N5).
        wireless.iwd.enable = lib.mkOverride 0 true;
        firewall.checkReversePath = "loose";
      };
      services = {
        resolved.enable = true;
        tailscale.enable = true;
      };
      # A hand-declared owner: the access point's namespace. Without it
      # IfState deletes the netns and the AP radio falls back into the
      # root namespace.
      clanServices.networking.owners.access-point.netns = ["^ap$"];
      systemd.services.ap-setup = {
        wantedBy = ["multi-user.target"];
        before = [
          "iwd.service"
          "ifstate.service"
          "network-pre.target"
        ];
        wants = ["network-pre.target"];
        after = ["systemd-modules-load.service"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = apSetup;
        };
      };
    };

    peer = {pkgs, ...}: {
      imports = [headscale.client];
      virtualisation = {
        cores = 1;
        memorySize = 1024;
        vlans = [
          1
          2
          3
        ];
      };
      environment.systemPackages = [pkgs.netcat];
      networking.firewall.checkReversePath = "loose";
      services.tailscale = {
        enable = true;
        openFirewall = true;
      };
    };

    vmhost = {pkgs, ...}: {
      virtualisation = {
        cores = 1;
        memorySize = 1536;
        vlans = [
          1
          2
          3
        ];
      };
      environment.systemPackages = [
        pkgs.jq
        pkgs.ethtool
      ];
      clanServices.networking.owners = {
        # what libvirtd or Incus switches on: ^tap, ^vnet
        vm.enable = true;
        # a guest in a named namespace is owned like any other (N8)
        guests.netns = ["^guest"];
      };
    };
  };

  testScript = ''
    import json

    ${noopHelper}

    SERVE = "/bin/sh -c 'while true; do echo ok | nc -l -p 8080; done'"
    IMAGE = "/etc/netif-test/image"

    def reaches_peer(runtime, name):
        host.wait_until_succeeds(f"{runtime} exec {name} ping -c1 -W2 192.168.1.3", timeout=30)

    def port_answers(port):
        peer.wait_until_succeeds(f"echo | nc -w2 192.168.1.2 {port} | grep ok >/dev/null", timeout=30)

    def container_links():
        links = json.loads(host.succeed("ip -j link show"))
        return sorted(l["ifname"] for l in links if l["ifname"].startswith(("docker", "br-", "podman", "veth")))

    def snapshot():
        return host.succeed(
            "ip -br link | sort; ip rule; ip route show table 52; "
            "ip -6 route show table 52; ip -4 -br addr show wlan1; ip netns list"
        )

    GUEST_FILE = "/run/netif/guest-ports.yaml"

    def link(name):
        return json.loads(vmhost.succeed(f"ip -d -j link show '{name}'"))[0]

    def guest(name, port, address):
        """A guest the way a hypervisor makes one: a namespace and a port on br0."""
        vmhost.succeed(
            f"ip netns add {name} && ip link add {port} type veth peer name eth0 netns {name} && "
            f"ip link set {port} master br0 up && ip -n {name} addr add {address}/24 dev eth0 && "
            f"ip -n {name} link set eth0 up && ip -n {name} link set lo up"
        )

    def reapply(times=1):
        for _ in range(times):
            # this suite restarts faster than systemd's start limit allows
            vmhost.succeed("systemctl reset-failed ifstate.service; systemctl restart ifstate.service")

    try:
        start_all()
        headscale.wait_for_unit("headscale.service", timeout=120)
        headscale.wait_for_open_port(443)
        headscale.succeed("headscale users create test")
        authkey = headscale.succeed("headscale preauthkeys -u 1 create --reusable").strip().splitlines()[-1]
        up = f"tailscale up --login-server https://headscale --auth-key {authkey}"
        peer.wait_for_unit("tailscaled.service")
        peer.succeed(up)
        peer_ip = peer.wait_until_succeeds("tailscale ip -4").strip()

        host.wait_for_unit("docker.service", timeout=180)
        vmhost.wait_for_unit("multi-user.target", timeout=180)
        peer.wait_for_unit("multi-user.target", timeout=180)
        vmhost.wait_until_succeeds("systemctl show -p Result --value ifstate.service | grep '^success$' >/dev/null", timeout=120)

        with subtest("IfState converges before network-online.target"):
            host.wait_for_unit("network-online.target", timeout=180)
            host.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            ifstate_done = int(host.succeed("systemctl show -p ExecMainExitTimestampMonotonic --value ifstate.service"))
            online = int(host.succeed("systemctl show -p ActiveEnterTimestampMonotonic --value network-online.target"))
            assert 0 < ifstate_done <= online, f"ifstate exited at {ifstate_done}, network-online at {online}"
            host.succeed("systemctl show -p After --value tailscaled.service | grep network-online.target >/dev/null")
            host.succeed("systemctl show -p Wants --value tailscaled.service | grep network-online.target >/dev/null")
            host.succeed("ip addr show eth1 | grep '192.168.1.2/24' >/dev/null")
            print("NETIF_REGISTRY_ORDER_OK")

        with subtest("Tailscale and iwd Wi-Fi come up beside IfState"):
            host.wait_for_unit("tailscaled.service")
            host.succeed(up)
            host.wait_until_succeeds(f"tailscale ping {peer_ip}", timeout=90)
            host.wait_for_unit("iwd.service")
            host.succeed("iwctl station wlan1 scan")
            host.wait_until_succeeds("iwctl station wlan1 get-networks | grep cafe >/dev/null", timeout=60)
            host.succeed("iwctl --passphrase cafe-secret station wlan1 connect cafe")
            host.wait_until_succeeds("ip -4 addr show wlan1 | grep '192.168.77.' >/dev/null", timeout=60)
            host.wait_until_succeeds("ping -c1 -W2 192.168.77.1", timeout=30)
            host.succeed("ip rule | grep -E '^5270:' >/dev/null")
            host.succeed("ip netns list | grep '^ap' >/dev/null")
            host.fail("ip link show wlan0")
            print("NETIF_REGISTRY_OWNERS_UP_OK")

        host.wait_until_succeeds("ping -c1 -W2 192.168.1.3", timeout=60)

        with subtest("the containers preset is on and names every object (N22)"):
            ignore = host.succeed("sed -n '/^parameters:/,$p' /etc/ifstate/ifstate.yaml")
            for regex in ["^docker", "^br-", "^podman", "^veth", "^netns-"]:
                assert regex in ignore, f"{regex} missing from parameters.ignore:\n{ignore}"
            print("NETIF_CONTAINERS_PRESET_OK")

        with subtest("Docker: default bridge, a user network, a published port"):
            host.succeed(f"docker load -i {IMAGE}")
            host.succeed(f"docker run -d --name c1 -p 8080:8080 probe:latest {SERVE}")
            host.succeed("docker network create probenet && docker run -d --name c2 --network probenet probe:latest")
            reaches_peer("docker", "c1")
            reaches_peer("docker", "c2")
            port_answers(8080)

        with subtest("rootful Podman: default bridge, a user network, a published port"):
            host.succeed(f"podman load -i {IMAGE}")
            host.succeed(f"podman run -d --cap-add NET_RAW --name p1 -p 8081:8080 localhost/probe:latest {SERVE}")
            host.succeed("podman network create pnet && podman run -d --cap-add NET_RAW --name p2 --network pnet localhost/probe:latest")
            reaches_peer("podman", "p1")
            reaches_peer("podman", "p2")
            port_answers(8081)
            # Podman's named namespaces are the reason the preset owns ^netns-
            host.succeed("ip netns list | grep '^netns-' >/dev/null")

        with subtest("two reapplies change nothing and break nothing (invariant 5)"):
            links = container_links()
            namespaces = host.succeed("ip netns list | sort")
            assert any(l.startswith("podman") for l in links) and any(l.startswith("docker") for l in links), links
            assert_ifstate_noop(host)
            assert_ifstate_noop(host)
            assert container_links() == links, (links, container_links())
            assert host.succeed("ip netns list | sort") == namespaces
            for runtime, name in [("docker", "c1"), ("docker", "c2"), ("podman", "p1"), ("podman", "p2")]:
                reaches_peer(runtime, name)
            port_answers(8080)
            port_answers(8081)
            print("NETIF_CONTAINERS_NOOP_OK")

        with subtest("containers started and removed after the reapplies"):
            host.succeed("podman run -d --cap-add NET_RAW --name p3 localhost/probe:latest")
            host.succeed("docker run -d --name c3 probe:latest")
            reaches_peer("podman", "p3")
            reaches_peer("docker", "c3")
            host.succeed("docker rm -f c2 && podman rm -f p2")
            assert_ifstate_noop(host)
            reaches_peer("docker", "c1")
            reaches_peer("podman", "p1")
            print("NETIF_CONTAINERS_CHURN_OK")

        with subtest("the uplink stays untrusted; the tools see only netif's link (N19, N41)"):
            trusted = host.succeed("nft list ruleset | grep 'trusted interfaces' || true")
            assert "eth1" not in trusted and "docker" not in trusted and "podman" not in trusted, trusted
            status = json.loads(host.succeed("netif-status --json"))
            assert [l["interface"] for l in status["links"]] == ["eth1"], status
            host.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            host.succeed("systemctl start netif-drift.service")
            print("NETIF_CONTAINERS_TOOLS_OK")

        print("NETIF_CONTAINERS_OK")

        with subtest("two IfState applies leave registry owners alone"):
            before = snapshot()
            for _ in range(2):
                host.succeed("systemctl restart ifstate.service")
                host.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            after = snapshot()
            assert before == after, f"IfState reapply changed owned state:\n{before}\n---\n{after}"
            assert_ifstate_noop(host)
            host.succeed("ip netns list | grep '^ap' >/dev/null")
            host.succeed("ping -c1 -W2 192.168.77.1")
            host.succeed(f"tailscale ping {peer_ip}")
            print("NETIF_REGISTRY_REAPPLY_OK")

        with subtest("without the registry IfState would remove them"):
            owned = host.succeed("ifstatecli --config /etc/ifstate/ifstate.yaml check 2>&1")
            host.succeed("yq 'del(.parameters.ignore)' /etc/ifstate/ifstate.yaml > /tmp/no-registry.yaml")
            bare = host.succeed("ifstatecli --config /tmp/no-registry.yaml check 2>&1")
            print(f"=== with registry\n{owned}\n=== without registry\n{bare}")
            for name in ["tailscale0", "wlan1", "#5270"]:
                assert name not in owned, f"{name} touched with the registry"
                assert name in bare, f"{name} untouched without the registry"
            print("NETIF_REGISTRY_CONTROL_OK")

        print("NETIF_REGISTRY_OK")

        with subtest("a bridge over one NIC found by MAC takes that NIC's MAC (N23)"):
            assert link("br0")["address"] == "${hostMac}", link("br0")
            assert vmhost.succeed("ethtool -P nic2").split()[-1] == "${hostMac}"
            assert link("nic2")["master"] == "br0"
            peer.wait_until_succeeds("ping -c2 -W2 192.168.2.1", timeout=60)
            peer.succeed("ip neigh show 192.168.2.1 | grep '${hostMac}' >/dev/null")
            reapply()
            assert link("br0")["address"] == "${hostMac}"
            print("NETIF_VMHOST_MAC_OK")

        with subtest("an explicit MAC on a bridge (N23)"):
            assert link("br2")["address"] == "${explicitMac}", link("br2")

        with subtest("a bridge over a VLAN carries traffic (N23)"):
            assert link("eth3.100")["master"] == "br1"
            peer.wait_until_succeeds("ping -c2 -W2 192.168.3.1", timeout=60)
            print("NETIF_VMHOST_VLAN_OK")

        with subtest("no guest yet: the include exists and matches nothing"):
            vmhost.succeed("grep -- \"- !include '/run/netif/guest-ports.yaml'\" /etc/ifstate/ifstate.yaml >/dev/null")
            assert vmhost.succeed(f"cat {GUEST_FILE}").strip() == '"^$"'
            assert_ifstate_noop(vmhost)

        with subtest("guest ports on a guest-ports bridge survive reapplies (N23)"):
            guest("guest1", "gp0", "192.168.2.50")
            # a tap device, as libvirt makes them, and a port with a dot in its name
            vmhost.succeed("ip tuntap add dev tap0 mode tap && ip link set tap0 master br0 up")
            vmhost.succeed("ip link add gx.1 type dummy && ip link set gx.1 master br0 up")
            # a name with a regex character: escaped, not a broken regex (N-A12)
            vmhost.succeed("ip link add 'gp(1' type dummy && ip link set 'gp(1' master br0 up")
            peer.wait_until_succeeds("ping -c1 -W2 192.168.2.50", timeout=30)
            reapply(2)
            listed = vmhost.succeed(f"cat {GUEST_FILE}").strip()
            print("guest ports regex:", listed)
            # the file is a YAML double-quoted string: the regex's \. is written \\.
            assert "gp0" in listed and "tap0" in listed and "gx\\\\.1" in listed and "gp\\\\(1" in listed and "nic2" not in listed, listed
            for port in ["gp0", "tap0", "gx.1", "gp(1"]:
                assert link(port)["master"] == "br0", link(port)
            assert "UP" in link("gp0")["flags"]
            vmhost.succeed("ip netns list | grep '^guest1' >/dev/null")
            peer.succeed("ping -c2 -W2 192.168.2.50")
            assert_ifstate_noop(vmhost)
            peer.succeed("ping -c2 -W2 192.168.2.50")
            print("NETIF_VMHOST_GUEST_PORTS_OK")

        with subtest("a port on a bridge without guestPorts is removed"):
            vmhost.succeed("ip link add stray0 type dummy && ip link set stray0 master br1 up")
            reapply()
            vmhost.fail("ip link show stray0")
            # the guest bridge was not touched by that
            assert link("gp0")["master"] == "br0"
            print("NETIF_VMHOST_PLAIN_BRIDGE_OK")

        with subtest("a guest that left: the next apply shrinks the list"):
            vmhost.succeed("ip link del gp0 && ip netns del guest1")
            reapply()
            listed = vmhost.succeed(f"cat {GUEST_FILE}").strip()
            assert "gp0" not in listed and "tap0" in listed, listed
            vmhost.succeed("ip link del tap0 && ip link del gx.1 && ip link del 'gp(1'")
            reapply()
            assert vmhost.succeed(f"cat {GUEST_FILE}").strip() == '"^$"'
            print("NETIF_VMHOST_SHRINK_OK")

        with subtest("a guest port that disappears during an apply fails the unit loudly (N37)"):
            vmhost.succeed("ip link add zz0 type dummy && ip link set zz0 master br0 up")
            # remove the port the moment the pre-apply step has listed it
            vmhost.succeed("(until grep -s zz0 /run/netif/guest-ports.list >/dev/null; do sleep 0.02; done; ip link del zz0) >/dev/null 2>&1 &")
            vmhost.succeed("systemctl reset-failed ifstate.service")
            vmhost.fail("systemctl restart ifstate.service")
            vmhost.succeed("journalctl -b -u ifstate.service --no-pager | grep 'gone or detached: zz0(br0)' >/dev/null")
            reapply()
            vmhost.succeed("test $(systemctl show -p Result --value ifstate.service) = success")
            print("NETIF_VMHOST_CHECK_OK")

        with subtest("the tools on a VM host (N41)"):
            status = json.loads(vmhost.succeed("netif-status --json"))
            bridge = [l for l in status["links"] if l["interface"] == "br0"][0]
            assert (bridge["kind"], bridge["state"]) == ("bridge", "UP") and "192.168.2.1/24" in bridge["addresses"], bridge
            vmhost.succeed("netif-preview | grep 'would change nothing' >/dev/null")
            vmhost.succeed("systemctl start netif-drift.service")
            assert_ifstate_noop(vmhost)
            assert_ifstate_noop(peer)

        print("NETIF_VMHOST_OK")
        print("NETIF_OWNERS_OK")
    except Exception:
        for command in [
            "ip -br link >&2; ip -br addr >&2; ip netns list >&2",
            "ip route show table all | grep -v -E '^(local|broadcast)' >&2",
            "nft list ruleset >&2",
            "docker ps -a >&2; podman ps -a >&2",
            "journalctl -b -u ifstate.service -u docker.service --no-pager | tail -n 150 >&2",
        ]:
            host.execute(command)
        for command in [
            "systemctl list-units --failed >&2",
            "journalctl -b -u ap-setup.service -u iwd.service -u tailscaled.service --no-pager | tail -n 200 >&2",
        ]:
            host.execute(command)
        for machine in [vmhost, peer]:
            for command in [
                "ip -br link >&2; ip -br addr >&2; ip netns list >&2",
                "bridge link >&2",
                "cat /run/netif/guest-ports.yaml /run/netif/guest-ports.list >&2",
                "sed -n '/^parameters:/,$p' /etc/ifstate/ifstate.yaml >&2",
                "journalctl -b -u ifstate.service --no-pager | tail -n 120 >&2",
            ]:
                machine.execute(command)
        raise
  '';
}
