# The stand-in cloud of the `ingress` suites with a cluster: a public and
# a private network, a route per node to its pod block, and the internet
# behind it. The internet and the private network do not meet.
{
  lib,
  # name -> host part, for the nodes and for the entry machines
  nodes,
  entries,
  # a node's cluster, when it is not the first: its `site` instance and
  # its `cilium.id`. Entry machines are in the first site
  others ? {},
  # entry machine -> more IPv6 addresses of its own /64
  more6 ? {},
}: let
  clusterOf = name:
    others.${
      name
    } or {
      site = "cloud";
      id = 1;
    };
  number = nodes // entries;
  names = builtins.attrNames number;
  nodeNames = builtins.attrNames nodes;
  private4 = lib.mapAttrs (_: n: "10.0.0.${toString n}") number;
  public4 = lib.mapAttrs (_: n: "198.51.100.${toString n}") number;
  public6 = lib.mapAttrs (_: n: "2001:db8:${toString n}::1") number;
  linkLocal = lib.mapAttrs (_: n: "fe80::${toString n}") number;
  # block N of the cluster's range (10.1 for the id 1, 10.3 for 2: the
  # Services have the one between) for the node whose host part is N (D170)
  podBlock4 = lib.genAttrs nodeNames (name: "10.${toString (2 * (clusterOf name).id - 1)}.${toString number.${name}}.0/24");
  privateGateway = "10.0.0.1";
  publicGateway4 = "198.51.100.1";
  publicGateway6 = "fe80::1";
  client4 = "192.0.2.10";
  client6 = "2001:db8:c::10";
  mtu = 1450;

  standIn = pkgs: script: {
    networking.firewall.enable = false;
    systemd.services.stand-in-net = {
      description = "The addresses of a stand-in machine";
      inherit script;
      wantedBy = ["multi-user.target"];
      after = ["network-online.target"];
      wants = ["network-online.target"];
      path = [pkgs.iproute2 pkgs.nftables pkgs.procps];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
    };
  };
  noManagementRoute = ''
    echo 0 > /proc/sys/net/ipv6/conf/eth0/accept_ra
    ip -6 route flush dev eth0 || true
    ip route flush dev eth0 || true
  '';
in {
  inherit private4 public4 public6 client4 client6 names;

  # inventory instances: `net`, the site `cloud`, and those of `others`
  instances = let
    site = siteName: hosts: {
      module.name = "site";
      module.input = "self";
      roles = let
        settings = {
          kind = "hcloud";
          links = {
            node = "private";
            public = "public";
          };
          network4 = "10.0.0.0/8";
        };
      in {
        node = {
          inherit settings;
          machines = lib.genAttrs (builtins.filter (name: (clusterOf name).site == siteName) nodeNames) (_: {});
        };
        host = {
          inherit settings;
          machines = lib.genAttrs hosts (_: {});
        };
      };
    };
  in
    {
      net = {
        module.name = "netif";
        module.input = "self";
        roles.default.machines = lib.genAttrs names (name: {
          settings.links = {
            public = {
              interface = "eth1";
              static = {
                ipv4 = ["${public4.${name}}/32"];
                ipv6 = ["${public6.${name}}/64" "${linkLocal.${name}}/64"] ++ map (a: "${a}/64") (more6.${name} or []);
              };
              gateway = {
                ipv4 = publicGateway4;
                ipv6 = publicGateway6;
                onLink = true;
              };
              ra = false;
            };
            private = {
              interface = "eth2";
              static.ipv4 = ["${private4.${name}}/32"];
              inherit mtu;
              routes = [
                {
                  destination = "10.0.0.0/8";
                  gateway = privateGateway;
                  onLink = true;
                }
              ];
              ra = false;
            };
          };
        });
      };
      cloud = site "cloud" (builtins.attrNames entries);
    }
    // lib.genAttrs (lib.unique (map (o: o.site) (builtins.attrValues others))) (name: site name []);

  # the two machines that are no machines of the clan's site
  provider = {pkgs, ...}:
    lib.recursiveUpdate (standIn pkgs ''
      ${noManagementRoute}
      for dev in eth1 eth2 eth3; do ip addr flush dev $dev; done
      ip link set eth2 mtu ${toString mtu}
      ip addr add ${publicGateway4}/32 dev eth1
      ip -6 addr add ${publicGateway6}/64 dev eth1 nodad
      ip addr add ${privateGateway}/32 dev eth2
      ip addr add 192.0.2.1/24 dev eth3
      # the flush took the link-local address, which neighbour discovery needs
      ip -6 addr add fe80::c1/64 dev eth3 nodad
      ip -6 addr add 2001:db8:c::1/64 dev eth3 nodad
      ${lib.concatMapStrings (name: ''
          ip route replace ${public4.${name}} dev eth1
          ip -6 route replace 2001:db8:${toString number.${name}}::/64 via ${linkLocal.${name}} dev eth1
          ip route replace ${private4.${name}} dev eth2
        '')
        names}
      ${lib.concatMapStrings (name: ''
          ip route replace ${podBlock4.${name}} via ${private4.${name}} dev eth2 onlink
        '')
        nodeNames}
      nft -f - <<'EOF'
      table inet provider {
        chain forward {
          type filter hook forward priority 0; policy accept;
          iifname "eth3" oifname "eth2" drop
          iifname "eth2" oifname "eth3" drop
          iifname "eth1" ip saddr 10.0.0.0/8 drop
        }
      }
      EOF
    '') {
      virtualisation.vlans = [1 2 3];
      boot.kernel.sysctl = {
        "net.ipv4.ip_forward" = 1;
        "net.ipv6.conf.all.forwarding" = 1;
        "net.ipv4.conf.all.rp_filter" = 0;
        "net.ipv4.conf.default.rp_filter" = 0;
        "net.ipv4.conf.all.send_redirects" = 0;
        "net.ipv4.conf.default.send_redirects" = 0;
      };
    };
  client = {pkgs, ...}:
    lib.recursiveUpdate (standIn pkgs ''
      ${noManagementRoute}
      ip addr flush dev eth1
      ip addr add ${client4}/24 dev eth1
      ip -6 addr add fe80::c10/64 dev eth1 nodad
      ip -6 addr add ${client6}/64 dev eth1 nodad
      ip route replace default via 192.0.2.1 dev eth1
      ip -6 route replace default via 2001:db8:c::1 dev eth1 metric 10
    '') {
      virtualisation.vlans = [3];
      environment = {
        systemPackages = [pkgs.curl];
      };
    };
}
