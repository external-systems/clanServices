# The build-time FRR config check (lib/frr-check.nix, SPEC.md D72)
# checks itself: every block the routed-fabric renderer writes passes
# `vtysh --dryrun` against the pinned FRR, and a line FRR rejects fails
# the build. A FRR bump that drops a command the renderer emits fails
# here, not on a deploy.
{lib, ...}: {
  perSystem = {pkgs, ...}: let
    frr = import ../lib/kube-cluster/frr.nix {inherit lib;};
    serviceCondition = import ../services/routed-fabric/service-condition.nix {inherit lib;};
    check = import ../lib/frr-conf-check.nix {inherit pkgs;};
    routes = {
      hosts = ["192.0.2.2/32" "2001:db8::2/128"];
      vips = ["198.51.100.0/24" "2001:db8:100::/64"];
      pods = [
        {
          cidr = "10.42.0.0/16";
          mask = 24;
        }
        {
          cidr = "fd42::/56";
          mask = 64;
        }
      ];
      services = ["10.43.0.0/16" "fd43::/112"];
      extra = ["203.0.113.0/24" "2001:db8:ff::/48"];
    };
    noRoutes = {
      hosts = [];
      vips = [];
      pods = [];
      services = [];
      extra = [];
    };
    adjacency = key: timerProfile: index: {
      inherit key timerProfile;
      remote = {
        ipv4 = "192.0.2.${toString index}";
        ipv6 = "2001:db8::${toString index}";
      };
      remoteAsn = 4200000000 + index;
      nextHopSelf = timerProfile == "site";
      prefixLimit = 64;
      import = routes;
      export = noRoutes;
    };
    sourceAddresses = {
      ipv4 = "192.0.2.1";
      ipv6 = "2001:db8::1";
    };
    # A spine with a site and a WAN adjacency and a Cilium peer, whose
    # Service aggregates follow the Cilium session: every renderer
    # branch, serving and drained.
    render = drained:
      pkgs.writeText "frr.conf" (frr.mkConfig {
        inherit drained;
        routerId = sourceAddresses.ipv4;
        inherit sourceAddresses;
        localAsn = 4200000001;
        adjacencies = [
          (adjacency "spine-a:leaf-a" "site" 2)
          (adjacency "spine-a:spine-b" "wan" 3)
        ];
        networks = ["192.0.2.1/32" "2001:db8::1/128"];
        extraConfig =
          frr.mkCilium {
            localAsn = 4200000001;
            inherit sourceAddresses routes;
            cluster = {
              name = "alpha";
              bgp.ciliumAsn = 4200001000;
            };
          }
          # R19: the Service aggregates on the Cilium session's condition
          + serviceCondition.render {
            localAsn = 4200000001;
            peers = map (index: (adjacency "x" "site" index).remote) [2 3];
            inherit (routes) services;
          };
      });
    broken = pkgs.writeText "frr.conf" ''
      router bgp 65001
       neighbor 192.0.2.2 remote-as external
      this-is-not-an-frr-command
    '';
    refused = pkgs.testers.testBuildFailure (check {
      name = "frr-conf-check-broken";
      conf = broken;
    });
  in {
    checks.frr-conf = pkgs.runCommand "frr-conf" {} ''
      # the renderer's output passes, serving and drained (DP-F22)
      test -e ${check {conf = render false;}}
      test -e ${check {
        name = "frr-conf-check-drained";
        conf = render true;
      }}
      # a line FRR rejects fails the build and names the line
      grep -F 'this-is-not-an-frr-command' ${refused}/testBuildFailure.log >/dev/null
      test "$(cat ${refused}/testBuildFailure.exit)" = 1
      touch $out
    '';
  };
}
