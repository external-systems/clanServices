# wireguard-mesh (specs/wireguard-mesh.md; D226, D227).
#
#   hub       IfState. On the internet; the entry machine of an `ingress`
#   home      NixOS's options with systemd-networkd, nftables. Behind
#             `router`
#   desk      IfState. The same LAN; nobody knows its address
#   far       NixOS's options with its scripts, iptables. On the internet at a known
#             address, open to the hub only
#   router    NAT between the LAN and the internet
#   stranger  on the internet
#
# Two meshes: `mesh`, whose hub does not relay, and `wide`, whose hub
# does. So the hub forwards packets, and only the rule keeps `mesh` shut.
{lib, ...}: let
  number = {
    desk = 1;
    far = 2;
    home = 3;
    hub = 4;
    router = 5;
    stranger = 6;
  };
  internet = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  lan = lib.mapAttrs (_: n: "192.168.2.${toString n}") number;
  hubSettings = {
    endpoint = internet.hub;
    sources = [internet.hub];
  };
  certs = pkgs:
    pkgs.runCommand "wireguard-mesh-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=app.site.test' \
        -addext "subjectAltName=DNS:app.site.test"
    '';
in {
  name = "wireguard-mesh";

  clan = {
    directory = ./.;
    test.useContainers = false;
    # here and not in `nodes`: the framework makes the vars from the clan
    machines.hub = {pkgs, ...}: {
      clan.core.vars.generators."ingress-front-certificate-app.site.test" = {
        prompts = lib.mkForce {};
        script = lib.mkForce ''
          cp ${certs pkgs}/cert.pem "$out/certificate"
          cp ${certs pkgs}/key.pem "$out/key"
        '';
      };
    };
    inventory = {
      machines = lib.mapAttrs (_: _: {}) number;
      instances = {
        cards = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = {
            hub.settings.links.internet = {
              interface = "eth1";
              static.ipv4 = ["${internet.hub}/24"];
              ra = false;
            };
            desk.settings.links.lan = {
              interface = "eth1";
              static.ipv4 = ["${lan.desk}/24"];
              gateway.ipv4 = lan.router;
              ra = false;
            };
          };
        };
        mesh = {
          module.name = "wireguard-mesh";
          module.input = "self";
          roles = {
            hub.machines.hub.settings = hubSettings;
            peer.machines = {
              home.settings.lan = {
                name = "workshop";
                address = lan.home;
              };
              desk.settings.lan.name = "workshop";
              far.settings.endpoint = internet.far;
            };
          };
        };
        wide = {
          module.name = "wireguard-mesh";
          module.input = "self";
          roles = {
            hub.machines.hub.settings =
              hubSettings
              // {
                relay = true;
                port = 51821;
              };
            peer.machines = lib.genAttrs ["home" "far"] (_: {settings.port = 51821;});
          };
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.hub.settings = {
              addresses.ipv4 = [internet.hub];
              certificates.default = "var";
            };
            backend.machines.home.settings.endpoints.app = {
              hostnames = ["app.site.test"];
              port = 8080;
              network = "mesh";
            };
          };
        };
      };
    };
  };

  nodes = let
    who = pkgs: port: {
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.whoami} --port ${toString port} --name ${toString port}";
        DynamicUser = true;
      };
    };
    tools = pkgs: [pkgs.curl pkgs.jq pkgs.socat pkgs.tcpdump];
  in {
    hub = {pkgs, ...}: {
      virtualisation.vlans = [1];
      environment.systemPackages = tools pkgs;
    };
    desk = {pkgs, ...}: {
      virtualisation.vlans = [2];
      environment.systemPackages = tools pkgs;
    };
    home = {pkgs, ...}: {
      virtualisation.vlans = [2];
      networking = {
        nftables.enable = true;
        defaultGateway = {
          address = lan.router;
          interface = "eth1";
        };
      };
      environment.systemPackages = tools pkgs;
      systemd.services = {
        app = who pkgs 8080;
        private = who pkgs 8081;
      };
    };
    far = {pkgs, ...}: {
      virtualisation.vlans = [1];
      # the test framework turns networkd on
      networking.wireguard.useNetworkd = false;
      environment.systemPackages = tools pkgs;
    };
    router = {
      virtualisation.vlans = [1 2];
      networking = {
        firewall.enable = false;
        nat = {
          enable = true;
          externalInterface = "eth1";
          internalInterfaces = ["eth2"];
        };
      };
    };
    stranger = {pkgs, ...}: {
      virtualisation.vlans = [1];
      environment.systemPackages = tools pkgs;
    };
  };

  testScript = ''
    FAR = "${internet.far}"


    def address(machine, link, family):
        flag = "-4" if family == 4 else "-6"
        return machine.succeed(f"ip {flag} -j addr show dev {link} scope global | jq -r '.[0].addr_info[0].local'").strip()


    def ping(source, target, wait=0):
        """Both families, by name."""
        command = f"ping -4 -c1 -W2 {target} && ping -6 -c1 -W2 {target}"
        if wait:
            source.wait_until_succeeds(command, timeout=wait)
            return True
        return source.execute(command)[0] == 0


    def key(machine, link):
        return machine.succeed(f"wg show {link} public-key").strip()


    def dropped(machine, table):
        """Packets of the mesh this machine refused to forward."""
        rules = machine.succeed(f"nft list table inet {table}")
        return sum(int(line.split("packets ")[1].split()[0]) for line in rules.splitlines() if "drop" in line and "packets " in line)


    start_all()
    for machine, unit in [(hub, "ifstate"), (desk, "ifstate"), (home, "systemd-networkd"), (far, "wireguard-wg-mesh")]:
        machine.wait_until_succeeds(f"systemctl show -p Result --value {unit}.service | grep '^success$' && ip link show wg-mesh", timeout=120)
    router.wait_for_unit("multi-user.target")

    with subtest("peers and the hub, by name, on both families"):
        for peer in [home, desk, far]:
            ping(peer, "hub.mesh", wait=90)
            ping(hub, f"{peer.name}.mesh", wait=60)
        fact("WM01 IfState and NixOS's options in one mesh, two peers dial out through NAT, one is dialled", far.execute("systemctl is-active wireguard-wg-mesh.service")[0] == 0 and home.execute("systemctl cat wireguard-wg-mesh.service")[0] != 0, "ifstate, networkd, scripts")

    with subtest("one LAN"):
        ping(desk, "home.mesh", wait=60)
        ends = dict(line.split() for line in home.succeed("wg show wg-mesh endpoints").strip().splitlines())
        at = ends[key(desk, "wg-mesh")]
        fact("WM02 two machines of one LAN link directly", at == "${lan.desk}:51820", at)
        router.succeed("iptables -I FORWARD -o eth1 -j DROP")
        alone = ping(home, "desk.mesh")
        router.succeed("iptables -D FORWARD -o eth1 -j DROP")
        fact("WM03 and stay linked without the hub", alone, "")
        ping(home, "hub.mesh", wait=60)

    with subtest("peers of different sites"):
        ping(home, "far.wide", wait=90)
        ping(far, "home.wide", wait=60)
        control("WM04 through a hub that relays they reach each other", True, "wide")
        # a peer that changes its own settings to try it anyway
        target = address(far, "wg-mesh", 4)
        home.succeed(f"wg set wg-mesh peer {key(hub, 'wg-mesh')} allowed-ips {address(hub, 'wg-mesh', 4)}/32,{address(hub, 'wg-mesh', 6)}/128,{target}/32")
        home.succeed(f"ip route replace {target}/32 dev wg-mesh")
        before = dropped(hub, "wireguard-mesh-mesh")
        tried = home.execute(f"ping -c3 -W1 {target}")[0]
        after = dropped(hub, "wireguard-mesh-mesh")
        verdict("WM04 through one that does not they do not, and the hub drops it", tried != 0 and after - before >= 3, f"{before} {after}")

    with subtest("the mesh is not trusted"):
        reach = {port: hub.execute(f"curl -sf --max-time 3 http://home.mesh:{port}/")[0] == 0 for port in [8080, 8081]}
        verdict("WM05 a port nobody opened is shut on the mesh", not reach[8081], str(reach))
        control("WM05 the backend's is open to the entry machine", reach[8080], str(reach))
        other = desk.execute("curl -sf --max-time 3 http://home.mesh:8080/")[0] == 0
        verdict("WM05b and to no other member", not other, "desk")
        answer = stranger.succeed("curl -sk --max-time 5 --resolve app.site.test:443:${internet.hub} https://app.site.test/")
        fact("WM06 `ingress` serves a backend over the mesh", "Name: 8080" in answer, answer[:120])

    with subtest("the mesh ends at the machine"):
        home.succeed("sysctl -w net.ipv4.ip_forward=1")
        hub.succeed(f"wg set wg-mesh peer {key(home, 'wg-mesh')} allowed-ips {address(home, 'wg-mesh', 4)}/32,{address(home, 'wg-mesh', 6)}/128,${lan.router}/32")
        hub.succeed("ip route replace ${lan.router}/32 dev wg-mesh")
        router.succeed("ip route replace 198.18.128.0/17 via ${lan.home}")
        before = dropped(home, "wireguard-mesh-mesh")
        tried = hub.execute("ping -c3 -W1 ${lan.router}")[0]
        after = dropped(home, "wireguard-mesh-mesh")
        verdict("WM07 a member is no way into the LAN behind it", tried != 0 and after - before >= 3, f"{before} {after}")
        home.succeed("nft delete table inet wireguard-mesh-mesh")
        control("WM07 without the rule it would be", hub.execute("ping -c3 -W1 ${lan.router}")[0] == 0, "")

    with subtest("who reaches a port"):
        far.succeed("systemctl stop wireguard-wg-mesh.service")
        far.succeed("systemd-run --unit=echo ${"$"}(command -v socat) UDP-RECVFROM:51820,fork EXEC:/run/current-system/sw/bin/cat")
        ask = f"echo hello | socat -t2 - UDP:{FAR}:51820"
        hub.wait_until_succeeds(f"{ask} | grep hello", timeout=30)
        control("WM08 a peer's port is open to the hub that dials it", True, FAR)
        verdict("WM08 and shut for a stranger", "hello" not in stranger.execute(ask)[1], FAR)

    hostile_finish()
    print("WIREGUARD_MESH_OK")
  '';
}
