# host-tuning

Kernel and link tuning for a machine's own networking, per machine in
the inventory. The design is `specs/host-tuning.md`, the promise DP-H4,
the decision D101. Its eval tests and VM suite live in
`services/host-tuning/`.

## What it sets

| Setting | Default | What it does |
|---|---|---|
| `tcp.congestionControl` | `bbr` | TCP congestion control for connections the host ends |
| `tcp.bufferMax` | 32 MiB | Socket buffer ceilings (`rmem_max`, `wmem_max`, `tcp_rmem`, `tcp_wmem`) |
| `tcp.notSentLowat` | 128 KiB | Unsent data a socket queues |
| `tcp.fastOpen` | `true` | TCP Fast Open (`tcp_fastopen = 3`) |
| `tcp.mtuProbing` | `true` | Path MTU probing after a black hole |
| `tcp.slowStartAfterIdle` | `false` | Slow start again after idle |
| `defaultQdisc` | `fq` | The qdisc of new links |
| `netdevMaxBacklog` | 16384 | Receive backlog per CPU |
| `preempt` | `null` | Preemption mode: `none`, `voluntary`, `full`, `lazy` (at boot and at once) |
| `irqbalance` | `true` | Spread interrupts over the CPUs |
| `cpuGovernor` | `null` | CPU frequency governor |
| `links.<name>.rps` | `false` | Receive packet steering over every CPU |
| `links.<name>.udpGroForwarding` | `false` | UDP GRO for forwarded traffic |
| `links.<name>.rings` | `null` | `max`: NIC rings to the driver's maximum |
| `links.<name>.shape` | `null` | CAKE egress shaping: `bandwidth`, `nat` |

## How it is applied

The service is a NixOS module on each machine of the instance. Nothing
changes until the machine is deployed (`clan machines update <machine>`).

| Setting | Becomes |
|---|---|
| the `tcp.*` sysctls, `defaultQdisc`, `netdevMaxBacklog` | `boot.kernel.sysctl`, applied at boot and on every switch |
| `tcp.congestionControl = "bbr"` | also `boot.kernelModules = [ "tcp_bbr" ]` |
| `preempt` | `preempt=<mode>` on the kernel command line, and the unit `host-tuning-<instance>-preempt`, which sets the mode at once (no reboot) |
| `irqbalance` | `services.irqbalance.enable` |
| `cpuGovernor` | the unit `host-tuning-<instance>-governor`; a machine without frequency scaling logs it and succeeds |
| `links.<name>.*` | one oneshot unit per link, `host-tuning-<instance>-link-<name>` (`ethtool`, `tc`, sysfs) |

A link unit runs:

- at boot, when the link is there;
- when the link appears later (hot-plug, a link IfState creates) and
  each time it comes back;
- never for a link that is absent: it is skipped and holds up no boot.

A step that fails fails the unit (`systemctl --failed` shows it). A link
with `shape` is claimed in netif's ownership registry, so an IfState
reapply keeps its CAKE.

## What it refuses (evaluation errors)

- CAKE or UDP GRO forwarding on a Cilium device: Cilium's bandwidth
  manager owns that qdisc and its BPF sees those packets.
- CAKE on a link whose qdisc another owner sets.
- A machine in two instances: the sysctls are global.

It never writes a forwarding, reverse-path, redirect or ARP sysctl.

On a cluster's node, leave `tcp.congestionControl`, `defaultQdisc` and
`tcp.slowStartAfterIdle` at their defaults, and `netdevMaxBacklog` at 1000
or more. Cilium writes those at each start, so another value is refused.

## Example

```nix
inventory.instances.tuning = {
  module = { name = "host-tuning"; input = "clanServices"; };
  roles.default.tags = [ "all" ];
  roles.default.machines.edge1.settings = {
    preempt = "full";
    cpuGovernor = "performance";
    links.enp1s0 = { rings = "max"; udpGroForwarding = true; };
  };
  roles.default.machines.router.settings.links.wan0.shape = {
    bandwidth = "95mbit";
    nat = true;
  };
};
```

A machine that also uses another module setting the same sysctls with
`lib.mkDefault` gets this service's value. A plain value set elsewhere is a
conflict that evaluation reports.

## Proof

- `host-tuning`: every setting reaches the kernel and the link; CAKE holds
  an upload near its rate; an IfState reapply keeps a claimed CAKE and
  clears an unclaimed one; a hot-plugged link is tuned.
- `<distro>-tailnet-tuned`: a cluster on the tailnet with every node
  tuned. Its sysctls and the cluster's hold together, and pods, policies
  and the public address work, after a reapply, a restart of tailscaled
  or Cilium, and a reboot.
- nix-unit `host-tuning`: the rendered values, the units and every
  refusal.
