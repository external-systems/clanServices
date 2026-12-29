# What the suites of a cluster's public addresses on the tailnet share:
# `gate` is the entry and no node, `client` a machine of the underlay that
# knows no tailnet. The provider is a route on the client.
{
  lib,
  distro,
  servers ? ["alpha"],
  workers,
  guests ? [],
}: let
  vip4 = "203.0.113.10";
  vip6 = "2001:db8:f::10";
  base = import ./tailnet-base.nix {
    inherit lib distro servers workers;
    guests = ["gate"] ++ guests;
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
        roles.entry.machines.gate.settings = {
          cluster = distro;
          uplink = "eth1";
        };
      };
      ${distro}.roles = lib.genAttrs ["server" "agent"] (_: {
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
          environment.systemPackages = [
            pkgs.curl
            pkgs.tcpdump
          ];
          environment.etc."service.json".text = service;
        };
        gate = {pkgs, ...}: {
          imports = [base.nodes.gate];
          environment.systemPackages = [pkgs.tcpdump];
        };
        alpha.imports = [base.nodes.alpha {environment.etc."tailnet/service.json".text = service;}];
      };
    inherit vip4 vip6;
    script =
      base.script
      + ''
        at = {}
        for machine in [${lib.concatStringsSep ", " (servers ++ workers)}, gate]:
            at[machine.name] = join(machine, key_of(machine.name))
        ready(alpha, ${builtins.toJSON (servers ++ workers)})
        # Before the pods: Cilium needs up to 20 s per node to take a new
        # namespace label to pods that run already, and refuses until then.
        alpha.succeed(f"{KUBECTL} label namespace default clan.lol/outside=allow --overwrite")
        web = start_web(alpha)
        alpha.succeed(f"{KUBECTL} apply -f /etc/tailnet/service.json")

        gate4 = gate.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        gate6 = gate.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client4 = client.succeed("ip -4 -o addr show eth1 | grep -oE '192[0-9.]+' | head -1").strip()
        client6 = client.succeed("ip -6 -o addr show eth1 | grep -oE '2001[0-9a-f:]+' | head -1").strip()
        client.succeed(f"ip route add ${vip4}/32 via {gate4}; ip -6 route add ${vip6}/128 via {gate6}")
      '';
  }
