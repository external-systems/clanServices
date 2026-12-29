# headscale

Self-hosted Tailscale for a clan (D102): Headscale serving its own TLS
(or behind the machine's nginx, D128, or an `ingress` instance, D212), Tailscale clients, and subnet routers that let an admin reach
fabric-only services (Grafana, the kube API) from anywhere without SSH
tunnels. Another clan joins with a client-only instance. The contract is
`specs/headscale.md`; the code, eval tests and VM suite are in
`services/headscale/`.

```nix
inventory.instances.tailnet = {
  module = {
    input = "clanServices";
    name = "headscale";
  };
  roles = {
    server.machines.s0.settings = {
      serverUrl = "https://hs.infra.example.org";   # Let's Encrypt, TLS-ALPN-01 on 443
      baseDomain = "tail.infra.example.org";        # MagicDNS
      users = ["home"];                             # another clan's clients
    };
    client.machines.s0.settings = {
      advertiseRoutes = ["fd00:100::/56"];          # the fabric's addresses
      forwardTo = ["fabric"];                       # routed-fabric's guard group
    };
  };
};
```

## How it fits

- **TLS:** Headscale listens on 443 itself (both families) with a
  certificate from its own ACME client (`TLS-ALPN-01`), or files. Its
  DNS records must be DNS-only: a Cloudflare-proxied name, or a
  Cloudflare Origin CA certificate, does not work for Tailscale clients.
- **Sharing 443 (D128):** `tls.mode = "nginx"` puts Headscale on
  `127.0.0.1:8085` and lets the machine's nginx serve its host on 80
  and 443 (ACME `HTTP-01`), so other sites on the same machine and
  address get their own virtual hosts. The machine sets
  `security.acme.acceptTerms` and `security.acme.defaults.email`. STUN
  stays on 3478/udp. The per-source limit on 443 then covers every
  site.
- **Joining:** one reusable pre-auth key per instance, made once on the
  server and kept in 1Password; clients read it from a shared prompted
  clan var (`headscale-<instance>-authkey`).
- **Routes:** a subnet router advertises prefixes, the generated policy
  approves them for the instance's own user, and the guards forward
  from `tailscale0` only into the `forwardTo` groups.
- **DNS:** MagicDNS names every node `<machine>.<baseDomain>`;
  `extraRecords` name fabric-only services. By default clients send
  every query to `nameservers`; `overrideLocalDns = false` is split DNS:
  only `baseDomain` goes to MagicDNS and a PC keeps its LAN's DNS (D123).
- **Limits (D124):** the firewall drops, per IPv4 address or IPv6 /64,
  new TCP connections to `port` over 30/min (burst 60) and STUN packets
  over 20/s (burst 100). Joined clients keep one connection open, so
  only floods and scanners hit it. nftables or iptables.
- **The server joins too:** a client role on the server's own machine
  needs no var; the server makes a one-hour, single-use key at boot.
- **Tags and CI (D121):** `tags` tags a node (through its pre-auth key) (`tag:cache` on the
  [attic](attic.md) server). The generated policy has a CI tag on by
  default: a GitHub runner that joins with an ephemeral key tagged
  `tag:ci` reaches `ci.reach` (`tag:cache:8080`) and nothing else. Users
  and tagged clients reach every node.

- **Clusters and other services (D266):** they export their tags, grants
  and routes, and the server writes the policy. A tagged machine needs a
  key of its own: run `headscale-<instance>-key <machine>` on the server
  and fill the var `headscale-<instance>-machine-authkey`.
- **Relays (D267):** `roles.relay.machines.<m>.settings = { hostname =
  "relay-0.infra.example.org"; region = 900; };` on a machine with public
  ports 443/tcp and 3478/udp. It keeps machines without a direct path
  connected when Headscale's machine is down.
- **Headscale down (D268):** running machines keep talking. A reboot is
  fine too when a relay runs on another machine; without one the rebooted
  machine reaches nobody until Headscale is back. Joining, new routes and policy changes wait.
- **MTU:** `mtu` of the client, 1360. Set it for the whole role, not one
  machine.
- **The clan network (D147):** the tailnet is a clan network with
  priority 2500. `clan ssh` and `clan machines update` reach a client at
  `<machine>.<baseDomain>` before clan-core's `internet` service and
  before `clan.core.networking.targetHost`, which stays the underlay
  fallback. A machine with `inventory.machines.<m>.deploy.targetHost`
  never uses it: leave that unset.

## Proof

VM suite `headscale` (`vm-test headscale --remote`): TLS served by
Headscale itself, a wrong key stays out, the tailnet in both families,
routes approved by the policy alone, forwarding only into the named
group, MagicDNS, split DNS, the per-source limit. Suite
`headscale-nginx`: the same behind nginx, with a second site on 443.
`headscale-policy`: the policy from the services' exports, and a relay.
`tailnet-headscale-down`: reboots while Headscale's machine is off.
`headscale-state`: backup and restore through
clan-core's `borgbackup`.
`headscale-ingress`: behind an `ingress` instance on another machine.
`headscale-front`: behind one on its own machine, with CrowdSec.
Suite `attic`: the server's own join, the CI tag reaches the
cache port and nothing else, an ephemeral CI node leaves. Let's Encrypt and real NAT traversal are the
consumer's field checks.
