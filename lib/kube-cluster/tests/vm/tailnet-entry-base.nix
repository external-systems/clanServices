# What the suites of a cluster's public addresses on the tailnet share:
# `gate` is the entry and no node, or `entries` names nodes that are
# entries too; `client` is a machine of the underlay that
# knows no tailnet. The provider is a route on the client.
{
  lib,
  distro,
  servers ? ["alpha"],
  workers,
  guests ? [],
  entries ? [],
  elastic ? [],
}: let
  hasGate = entries == [];
  vip4 = "203.0.113.10";
  vip6 = "2001:db8:f::10";
  base = import ./tailnet-base.nix {
    inherit lib distro servers workers elastic;
    guests = lib.optional hasGate "gate" ++ guests;
    ownUplink = entries;
    outsiders = ["client"];
  };
  service = builtins.toJSON {
    apiVersion = "v1";
    kind = "Service";
    metadata = {
      name = "web";
      namespace = "default";
      labels."clan.lol/pool" = "public";
      annotations."lbipam.cilium.io/ips" = "${vip4},${vip6}";
    };
    spec = {
      type = "LoadBalancer";
      externalTrafficPolicy = "Local";
      ipFamilyPolicy = "RequireDualStack";
      ipFamilies = ["IPv4" "IPv6"];
      selector.app = "web";
      ports = [
        {
          port = 80;
          targetPort = 8080;
        }
      ];
    };
  };
in
  lib.recursiveUpdate (removeAttrs base ["script"]) {
    clan.inventory.instances = {
      edge = {
        module.name = "edge";
        module.input = "self";
        roles.entry.machines =
          if hasGate
          then {
            gate.settings = {
              cluster = distro;
              uplink = "eth1";
            };
          }
          else
            lib.genAttrs entries (_: {
              settings = {
                cluster = distro;
                uplink = "public";
              };
            });
      };
      ${distro}.roles = lib.genAttrs ["server" "agent" "elastic"] (_: {
        settings.pools.public = {
          blocks = ["${vip4}/32" "${vip6}/128"];
          delivery = "shared-bgp";
          public = true;
        };
      });
    };
    nodes =
      base.nodes
      // {
        client = {pkgs, ...}: {
          # what the pods ask for on their way out
          networking.firewall.allowedTCPPorts = [8000];
          environment.systemPackages = [
            pkgs.curl
            pkgs.tcpdump
            pkgs.nftables
            pkgs.python3
            (pkgs.writeShellApplication {
              name = "hold-all";
              runtimeInputs = [pkgs.coreutils pkgs.curl];
              text = ''
                rm -rf /tmp/held; mkdir /tmp/held
                for n in $(seq 40); do
                  host=${vip4}
                  if [ $((n % 2)) = 0 ]; then host='[${vip6}]'; fi
                  curl -sN "http://$host/cgi-bin/stream" > "/tmp/held/$n" &
                done
                wait
              '';
            })
            (pkgs.writeShellApplication {
              name = "ask-all";
              # A transient unit has no path of its own.
              runtimeInputs = [pkgs.coreutils pkgs.curl];
              text = ''
                port=20000
                while [ ! -e /tmp/stop ]; do
                  port=$((port + 1))
                  host=${vip4}
                  if [ $((port % 2)) = 0 ]; then host='[${vip6}]'; fi
                  (
                    at=$(date +%s.%N | cut -c1-14)
                    code=$(curl -s -m 2 --local-port "$port" -o /dev/null -w '%{http_code}' "http://$host/cgi-bin/ip" || true)
                    echo "$at $port $code" >> /tmp/answers
                  ) &
                  sleep 0.2
                done
                wait
              '';
            })
          ];
          environment.etc."service.json".text = service;
        };
        alpha.imports = [base.nodes.alpha {environment.etc."tailnet/service.json".text = service;}];
      }
      // lib.optionalAttrs hasGate {
        gate = {pkgs, ...}: {
          imports = [base.nodes.gate];
          environment.systemPackages = [pkgs.tcpdump];
        };
      };
    inherit vip4 vip6;
    script =
      base.script
      + ''
        at = {}
        for machine in [${lib.concatStringsSep ", " (servers ++ workers ++ lib.optional hasGate "gate")}]:
            at[machine.name] = join(machine, key_of(machine.name))
        ready(alpha, ${builtins.toJSON (servers ++ workers)})
        # Before the pods: Cilium needs up to 20 s per node to take a new
        # namespace label to pods that run already, and refuses until then.
        alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow --overwrite")
        web = start_web(alpha)
        alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/service.json")

        client4 = client.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        client6 = client.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()

        def provide(machine, link):
            """The provider sends the public addresses to this machine from
            now on, and takes them from no other."""
            to4 = machine.succeed(f"ip -4 -o addr show {link} | grep -oE '192[0-9.]+' | head -1").strip()
            to6 = machine.succeed(f"ip -6 -o addr show {link} | grep -oE '2001[0-9a-f:]+' | head -1").strip()
            mac = machine.succeed(f"cat /sys/class/net/{link}/address").strip()
            client.succeed(f"ip route replace ${vip4}/32 via {to4}; ip -6 route replace ${vip6}/128 via {to6}")
            rules = f"table inet provider; flush table inet provider; table inet provider {{ chain in {{ type filter hook input priority -50; ip saddr ${vip4} ether saddr != {mac} counter drop; ip6 saddr ${vip6} ether saddr != {mac} counter drop; }}; }}"
            client.succeed(f"echo '{rules}' | nft -f -")
            return to4, to6

        ${lib.optionalString hasGate ''gate4, gate6 = provide(gate, "eth1")''}

        def ask(address, count):
            """The client asks `count` times: how often it was answered, and
            the addresses the pods saw."""
            host = f"[{address}]" if ":" in address else address
            out = client.succeed(f"for i in $(seq {count}); do curl -s -m 3 http://{host}/cgi-bin/ip || echo failed; done").split()
            return [line.strip("[]").removeprefix("::ffff:") for line in out]

        def now():
            return float(client.succeed("date +%s.%N"))

        def start_asking():
            """Five requests a second, both families in turn, none waits for
            another. Each has a port of its own, so it can be followed."""
            client.succeed("rm -f /tmp/stop /tmp/answers; touch /tmp/answers; systemd-run --unit=asking --collect ask-all")

        def stop_asking(what):
            """The requests that failed: [(when, port)]."""
            client.succeed("touch /tmp/stop; sleep 4")
            lines = [line.split() for line in client.succeed("sort /tmp/answers").splitlines()]
            failed = [(float(line[0]), line[1]) for line in lines if line[2] != "200"]
            print(f"{what}: {len(failed)} of {len(lines)} requests failed: {failed[:40]}")
            assert len(lines) > 20, lines
            return failed

        def held():
            """The long connections: {number: (pod, seconds it has run)}."""
            found = {}
            for line in client.succeed("cd /tmp/held; for n in *; do echo $n $(head -1 $n) $(tail -1 $n); done").splitlines():
                parts = line.split()
                if len(parts) == 3 and parts[2].isdigit():
                    found[parts[0]] = (parts[1], int(parts[2]))
            return found

        def broken():
            """The long connections that no longer run."""
            before = held()
            client.succeed("sleep 8")
            after = held()
            return {number for number, (_, at) in before.items() if after[number][1] < at + 5}
      '';
  }
