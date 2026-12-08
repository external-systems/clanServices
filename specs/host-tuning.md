# host-tuning: the current contract

The contract of the `host-tuning` service, as built in
`services/host-tuning/default.nix`. Decision D101 (`specs/decisions.md`);
clause DP-H4 of `specs/data-plane-contract.md`.
Status words: `planned`, `built`, `proven` (`specs/decisions.md` §1).

## 1. Model

- Kernel and link tuning for a machine's own networking, chosen per
  machine in the inventory. A consumer needs this repo only (owner,
  2026-12-07): no `modules` input.
- One role, `default`. One instance per machine: the sysctls are global
  (asserted).
- It tunes; it never decides a path. It writes no forwarding,
  reverse-path, redirect, source-route or ARP sysctl (netif and the guards
  own them), and no qdisc or offload the Cilium datapath relies on.
- Values are set at plain priority: a module's `lib.mkDefault` of the same
  sysctl loses without an error; a plain value elsewhere is a conflict
  that evaluation reports.

Status of the whole file: `built`; the PR's full run proves it with the VM suite `host-tuning`, and
beside the kube data plane by `<distro>-data-plane`, `<distro>-hostile`
and `<distro>-edge` (each runs an instance), where §5 names a proof.

## 2. Options

| Option | Default | Kernel object |
| --- | --- | --- |
| `tcp.congestionControl` | `bbr` | `net.ipv4.tcp_congestion_control` (and `tcp_bbr` loaded) |
| `tcp.bufferMax` | 33554432 | `net.core.{r,w}mem_max`, the max of `net.ipv4.tcp_{r,w}mem` |
| `tcp.notSentLowat` | 131072 | `net.ipv4.tcp_notsent_lowat` |
| `tcp.fastOpen` | `true` | `net.ipv4.tcp_fastopen = 3` |
| `tcp.mtuProbing` | `true` | `net.ipv4.tcp_mtu_probing = 1` |
| `tcp.slowStartAfterIdle` | `false` | `net.ipv4.tcp_slow_start_after_idle` |
| `defaultQdisc` | `fq` | `net.core.default_qdisc` |
| `netdevMaxBacklog` | 16384 | `net.core.netdev_max_backlog` |
| `preempt` | `null` | `preempt=` on the kernel command line and `/sys/kernel/debug/sched/preempt` at once |
| `irqbalance` | `true` | `services.irqbalance` |
| `cpuGovernor` | `null` | every CPU's `scaling_governor`; a machine without frequency scaling logs it and stays |
| `links.<name>.rps` | `false` | every `rx-*/rps_cpus`: all CPUs |
| `links.<name>.udpGroForwarding` | `false` | `ethtool -K <link> rx-udp-gro-forwarding on` |
| `links.<name>.rings` | `null` | `max`: `ethtool -G` to the driver's maximum, only when it differs |
| `links.<name>.shape` | `null` | `tc qdisc replace dev <link> root cake bandwidth <rate> [nat]` |

A link's settings are a oneshot unit (`host-tuning-<instance>-link-<name>`)
wanted by multi-user.target and by the link's device unit, with the
link's path as its condition: a link present at boot runs it at boot, a
link that appears later (hot-plug, a link IfState creates) runs it then,
an absent link is skipped and holds up no boot job, and a link that comes
back runs it again. It fails visibly when a step fails.

## 3. Refusals (evaluation errors, DP-H4)

| Setting | Refused on | Why |
| --- | --- | --- |
| `shape` | a Cilium device | Cilium's bandwidth manager owns its root qdisc (fq, EDT pacing) |
| `udpGroForwarding` | a Cilium device | Cilium's BPF translates and redirects those packets; GRO-merged UDP through it is not proven |
| `shape` | a link whose qdisc another owner claims | one qdisc owner per link (specs/netif.md N6) |
| a second instance | the same machine | the sysctls are global |

A Cilium device is a name in the kube service's qdisc claim
(`clanServices.networking.owners.cilium.qdiscs`, its `devices`). It is
read whether or not that owner is on. `rps`, `rings`, the sysctls,
`preempt`, `irqbalance` and the governor are allowed on every node: the
kube suites run with them.

A shaped link is claimed in the ownership registry
(`owners.host-tuning-<instance>.qdiscs`), so an IfState reapply leaves its
CAKE. A machine without netif has no registry and needs no claim.

## 4. What it does not offer

| Idea | Why not |
| --- | --- |
| `mitigations=off` | Pods are untrusted tenants |
| BBRv3, a custom kernel | Not in mainline; a custom kernel loses the binary cache |
| BIG TCP | Cilium's: needs mlx4, mlx5 or ice NICs |
| XDP | D99 |
| Jumbo frames, `nohz_full`, `isolcpus`, sched_ext | No jumbo path; overkill for the fleet's size; sched_ext is experimental for servers |
| Conntrack table sizes | The kernel scales them with memory; Cilium keeps its own (D100) |

## 5. Suites

| Suite | What it proves |
| --- | --- |
| `host-tuning` | HT01 to HT13: every sysctl, `preempt=none` at boot and at once, the governor unit on a VM without frequency scaling, RPS, UDP GRO forwarding, the ring unit, CAKE at its rate (an upload held near 40 Mbit, faster without it), BBR on the host's TCP, a hot-plugged link tuned. HT20: an IfState reapply leaves the claimed CAKE; its control clears an unclaimed one on a declared link |
| `<distro>-data-plane`, `<distro>-hostile`, `<distro>-edge` | HT30: every link unit of the suite ran and exited 0, preempt is active. Every verdict of those suites with `preempt=full`, the default sysctls, RPS on Cilium devices, and (edge) CAKE and UDP GRO forwarding on a border's uplink |
| nix-unit `host-tuning` | The rendered values, the units, the claim, every refusal of §3 |

## 6. Upstream facts

- Linux 6.18 with PREEMPT_DYNAMIC (NixOS's kernel, built with
  `PREEMPT_LAZY` as the default) takes `preempt=none|voluntary|full|lazy`
  at boot (`kernel/sched/core.c`, `sched_dynamic_mode`), and the same
  words through `/sys/kernel/debug/sched/preempt`.
- `tcp_bbr` and `sch_fq` are modules in NixOS's kernel; the default
  congestion control is `cubic`.
