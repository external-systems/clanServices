# ingress-networks: one instance, backends on two networks
# (specs/ingress.md §7.2; D218, D223).
#
#   gate   role `entry`. eth1 is the LAN (a `site`), eth2 the VPN: a
#          second switch that a fixture exports as `private_network`
#   back   `near` (the LAN, by default) and `far` (`network = "mesh"`)
#   other  on both networks and no entry machine; also gate's default
#          route, so it sees what leaves gate by the wrong link
{lib, ...}: let
  number = {
    back = 1;
    gate = 2;
    other = 3;
  };
  lan = lib.mapAttrs (_: n: "192.168.1.${toString n}") number;
  vpn = lib.mapAttrs (_: n: "192.168.2.${toString n}") number;
  near = 8081;
  far = 8082;
  hosts = ["near.site.test" "far.site.test"];
  certs = pkgs:
    pkgs.runCommand "ingress-networks-certs" {nativeBuildInputs = [pkgs.openssl];} ''
      mkdir -p $out
      openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
        -out $out/cert.pem -keyout $out/key.pem -subj '/CN=site.test' \
        -addext "subjectAltName=DNS:*.site.test"
    '';
in {
  name = "ingress-networks";

  clan = {
    directory = ./.;
    test.useContainers = false;
    modules.vpn = {
      _class = "clan.service";
      manifest = {
        name = "vpn";
        description = "Test fixture: a VPN's exports";
        categories = ["Network"];
        readme = "Test fixture only.";
        exports.out = ["private_network"];
      };
      roles.peer = {
        description = "A member.";
        perInstance = {
          machine,
          mkExports,
          ...
        }: {
          exports = mkExports {
            private_network = {
              interface = "eth2";
              ipv4 = vpn.${machine.name};
            };
          };
        };
      };
    };
    # here and not in `nodes`: the framework makes the vars from the clan
    machines.gate = {pkgs, ...}: {
      clan.core.vars.generators = lib.listToAttrs (map (host:
          lib.nameValuePair "ingress-front-certificate-${host}" {
            prompts = lib.mkForce {};
            script = lib.mkForce ''
              cp ${certs pkgs}/cert.pem "$out/certificate"
              cp ${certs pkgs}/key.pem "$out/key"
            '';
          })
        hosts);
    };
    inventory = {
      machines = lib.mapAttrs (_: _: {}) number;
      instances = {
        cards = {
          module.name = "netif";
          module.input = "self";
          roles.default.machines = lib.genAttrs ["back" "gate"] (name: {
            settings.links = {
              lan = {
                interface = "eth1";
                static.ipv4 = ["${lan.${name}}/24"];
                static.ipv6 = ["2001:db8:1::${toString number.${name}}/64"];
                gateway.ipv4 = lib.mkIf (name == "gate") lan.other;
                ra = false;
              };
              vpn = {
                interface = "eth2";
                static.ipv4 = ["${vpn.${name}}/24"];
                ra = false;
              };
            };
          });
        };
        home = {
          module.name = "site";
          module.input = "self";
          roles.host = {
            settings = {
              kind = "lan";
              links.node = "lan";
            };
            machines = lib.genAttrs ["back" "gate"] (_: {});
          };
        };
        mesh = {
          module.name = "vpn";
          module.input = "self";
          roles.peer.machines = lib.genAttrs ["back" "gate"] (_: {});
        };
        front = {
          module.name = "ingress";
          module.input = "self";
          roles = {
            entry.machines.gate.settings = {
              addresses.ipv4 = [lan.gate];
              certificates.default = "var";
            };
            backend.machines.back.settings.endpoints = {
              near = {
                hostnames = ["near.site.test"];
                port = near;
              };
              far = {
                hostnames = ["far.site.test"];
                port = far;
                network = "mesh";
              };
            };
          };
        };
      };
    };
  };

  nodes = let
    who = pkgs: name: port: {
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.whoami} --port ${toString port} --name ${name}";
        DynamicUser = true;
        Restart = "always";
      };
    };
  in {
    back = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      systemd.services = {
        near = who pkgs "near" near;
        far = who pkgs "far" far;
      };
    };
    gate = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      environment.systemPackages = [pkgs.curl];
    };
    other = {pkgs, ...}: {
      virtualisation.vlans = [1 2];
      networking.firewall.enable = false;
      environment.systemPackages = [pkgs.curl pkgs.tcpdump];
    };
  };

  testScript = ''
    LAN = "${lan.back}"
    VPN = "${vpn.back}"
    NEAR = ${toString near}
    FAR = ${toString far}

    start_all()
    gate.wait_for_unit("ingress-front.service")
    for unit in ["near", "far"]:
        back.wait_for_unit(f"{unit}.service")
    other.wait_for_unit("multi-user.target")


    def site(name):
        return other.execute(f"curl -sk --max-time 5 --resolve {name}.site.test:443:${lan.gate} https://{name}.site.test/")[1]


    def reaches(machine, address, port):
        return machine.execute(f"curl -sf --max-time 3 http://{address}:{port}/")[0] == 0


    with subtest("each backend is reached over its own network"):
        other.wait_until_succeeds("curl -skf --max-time 5 --resolve near.site.test:443:${lan.gate} https://near.site.test/", timeout=60)
        answer = site("near")
        fact("IW01 the shared site is the default", "Name: near" in answer and "RemoteAddr: ${lan.gate}:" in answer, answer[:200])
        answer = site("far")
        fact("IW02 the named network carries the other one", "Name: far" in answer and "RemoteAddr: ${vpn.gate}:" in answer, answer[:200])

    with subtest("a port is open to the entry machine, on its network only"):
        control("IW03 the entry machine reaches both", reaches(gate, LAN, NEAR) and reaches(gate, VPN, FAR), "")
        verdict("IW03a another machine of the LAN does not", not reaches(other, LAN, NEAR), "near")
        verdict("IW03b another member of the VPN does not", not reaches(other, VPN, FAR), "far")
        verdict("IW03c the entry machine does not over the other network", not reaches(gate, LAN, FAR) and not reaches(gate, VPN, NEAR), "crossed")

    with subtest("with its network down nothing leaves by the default route"):
        gate.succeed("ip link set eth2 down")
        fact("IW04 the way to the backend is now the default route", "dev eth1" in gate.succeed(f"ip route get {VPN}"), "")
        other.succeed("systemd-run --unit=watch --setenv=PATH=\"$PATH\" sh -c 'tcpdump -lnni eth1 dst host ${vpn.back} > /tmp/seen 2>/tmp/ready'")
        other.wait_until_succeeds("grep 'listening on' /tmp/ready", timeout=30)
        gate.execute(f"curl -s --max-time 3 http://{VPN}:9999/")
        site("far")
        gate.execute(f"curl -s --max-time 3 http://{VPN}:{FAR}/")
        other.wait_until_succeeds("grep '\\.9999' /tmp/seen", timeout=15)
        seen = other.succeed("cat /tmp/seen")
        control("IW05 a packet to another port does leave that way", ".9999" in seen, "")
        verdict("IW05 a packet to the backend does not", f".{FAR}" not in seen, seen[-300:])
        assert "Name: near" in site("near"), "the backend on the LAN stopped too"

    with subtest("and it comes back with the network"):
        gate.succeed("ip link set eth2 up")
        gate.execute("ip addr replace ${vpn.gate}/24 dev eth2")
        other.wait_until_succeeds("curl -sk --max-time 5 --resolve far.site.test:443:${lan.gate} https://far.site.test/ | grep 'Name: far'", timeout=60)

    hostile_finish()
    print("INGRESS_NETWORKS_OK")
  '';
}
