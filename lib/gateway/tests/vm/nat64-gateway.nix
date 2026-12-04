# A provider's NAT64 gateway for VM suites (netif-v6only,
# k3s-clat-mapped). It is the translator of the `nat-gateway` service
# (lib/gateway/nat64.nix), set directly: every IPv6-only proof runs the
# service's code (specs/data-plane-contract.md DP-G5). There is no
# fixture translator.
#
# eth1 faces the IPv6 clients, eth2 the IPv4 internet. `corefile` is the
# provider's DNS64 (`v6only-host.nix`): a provider network may offer one.
# Our own DNS64 is removed (specs/gateway.md §14.5 point 1); the services
# never run one.
{
  base,
  pool,
  # the IPv6 sources (prefixes) that may use the gateway
  allow,
  inside,
  outside,
  routes ? [],
  corefile ? null,
}: {
  pkgs,
  lib,
  ...
}: {
  imports = [
    base
    ../../default.nix
  ];
  virtualisation = {
    cores = 1;
    memorySize = 1024;
    vlans = [
      1
      2
    ];
  };
  environment.systemPackages = [
    pkgs.tcpdump
    pkgs.conntrack-tools
    pkgs.curl
    pkgs.dig
    pkgs.coredns
  ];
  clanServices.gateway.nat64 = {
    enable = true;
    pool6 = pool;
    uplinks = ["eth2"];
    allow.trusted = allow;
    limits = lib.genAttrs ["default" "trusted"] (_: {
      newFlows = 200;
      newFlowsBurst = 4000;
      packets = 200000;
      packetsBurst = 400000;
    });
    # nothing follows this gateway's beacon: a provider's prefix is
    # static (the CLAT's `provider` mode)
    health.targets = ["198.51.100.80" "198.51.100.81" "198.51.100.82"];
  };
  networking = {
    # the DNS64 listener, for the declared sources only
    firewall.extraInputRules = lib.mkAfter ''
      ip6 saddr { ${lib.concatStringsSep ", " allow} } meta l4proto { tcp, udp } th dport 53 accept
    '';
    ifstate.settings = {
      interfaces = {
        eth1 = {
          addresses = inside;
          link = {
            kind = "physical";
            state = "up";
          };
        };
        eth2 = {
          addresses = outside;
          link = {
            kind = "physical";
            state = "up";
          };
        };
      };
      routing.routes = routes;
    };
  };
  services.coredns = lib.mkIf (corefile != null) {
    enable = true;
    config = corefile;
  };
  systemd.services.coredns = lib.mkIf (corefile != null) {after = ["ifstate.service"];};
}
