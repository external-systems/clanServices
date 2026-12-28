# Probe G: a plain tunnel inside the tailnet (2026-12-28)

Question: can a public address be spread over several machines through the
tailnet, with the client's own address kept (`specs/tailnet.md`, option G)?

Probe: `tailnet-probes/g-datapath.nix`, run with `tailnet-probes/run`. Eight
VMs: a provider that routes the public addresses to one machine and drops
forged senders, a client, Headscale 0.30.0-beta.1, two entry machines, three
backends. No Kubernetes and no Cilium yet: this is the network part alone.

## Results

| | tailnet MTU 1280 | tailnet MTU 1360 |
|---|---|---|
| IPv4: answered, spread over three, client's address kept | 60 of 60, yes, yes | 60 of 60, yes, yes |
| IPv6: the same | does not work | 60 of 60, yes, yes |
| The entry moves to the other machine, a request every 50 ms | 1 lost | 1 lost of 100 |
| A backend is taken out and put back | works | works, both families |
| Packets with a forged sender at the provider | 140, all from the broken IPv6 | 0 |

## Learned

- **IPv6 needs a raised tailnet MTU.** GRE takes 24 bytes, so 1280 leaves
  1256, and Linux turns IPv6 off on a link below 1280.
- **Headscale's rule `*` does not allow GRE.** With `ip: ["*"]` alone nothing
  passes; `ip: ["*", "gre:*"]` works. The generated policy must name `gre`.
- **IPv6 ECMP needs nexthop objects.** A plain multipath route with
  device-only hops is refused for IPv6. Nexthop groups work for both families,
  and members can be replaced while running.
- One GRE device in `external` mode serves every peer: the peer's tailnet
  address is in the route, so a new worker needs no new device.

## Not shown yet

- Cilium in the path (a real Service, both modes), and the routes coming from
  BGP instead of the test script.
- A backend or entry that dies without notice. The move above was planned.
- Speed: 0.24 Gbit/s in these nested VMs says nothing about real servers.
