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

## With real Cilium

Probe: `tailnet-probes/g-cilium.nix`. The three backends are a k3s cluster
with Cilium 1.20.5, one pod each, behind a LoadBalancer Service with
`externalTrafficPolicy: Local`. The two entries run no Kubernetes. Tailnet
MTU 1360. Final code, four runs: VXLAN twice, Geneve and native once each.

| | VXLAN | Geneve | native |
|---|---|---|---|
| Nodes Ready on their tailnet addresses, both families | yes | yes | yes |
| Pod to pod on another node, own address kept, both families | yes | yes | yes |
| Service: 60 of 60 per family, over three nodes, client's address kept | yes | yes | yes |
| Forged senders at the provider | 0 | 0 | 0 |
| A backend out and back in, 30 of 30 per family | yes | yes | yes |
| Requests lost when the entry moves | 6, 6 | 6 | 5 |

So the packet path of G does not depend on the Cilium mode. The spread is the
kernel's ECMP over a nexthop group that the test script wrote by hand: no BGP
ran in this probe.

Learned:

- **The node IP works as planned**: joined first, then `node-ip` written to
  `config.yaml.d/50-node-ip.yaml`, then k3s started. No flag.
- **One multipoint GRE device per entry is enough**, with the worker's tailnet
  address as next hop (IPv6: `::a.b.c.d`). It needs one permanent neighbour
  entry per worker, or the entry sends to itself (`tailnet-probes/mgre.sh`).
  A worker has one GRE device per entry.
- **Native mode must give up the 24 bytes of GRE too.** Pods at 1360 behind a
  1336 tunnel got stuck on large downloads; Cilium's MTU at 1336 fixed it.
  Tunnel-mode pods are at 1310 already.
- **Route table 200 is not ours.** Cilium deleted the IPv4 reply route there
  within a second, on some nodes only. `lib/ip.nix` already reserves it; the
  probe did not look.
- **An idle worker answers after about 6 s.** The same wait explains the 5 or
  6 requests lost in the move. Suspected cause, not shown: the lab has no
  working DERP relay, so nothing carries packets while an idle direct path
  wakes up. BGP or BFD sessions would keep the path awake.
- Without `gre:*` in the policy nothing passes, in every mode.

## Not shown yet

- The routes coming from BGP instead of the test script.
- An entry on a cluster node: here the entries ran no Cilium.
- A backend or entry that dies without notice. The move above was planned.
- Speed: 0.24 Gbit/s in these nested VMs says nothing about real servers.
