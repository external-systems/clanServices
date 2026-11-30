# Run H: modes and monitoring (probes 22 and 23)

- Branch `probes-2026-11-30-h` (from `data-plane-contract`). Prototype of T9:
  `lib/kube-cluster/service.nix` sets `everyMode = null` (a server may have a
  "Kubernetes off" mode). New part `kubeoff` of `ha.nix`, suite
  `k3s-kubeoff`: three servers; gamma gets modes `default` and `kubeoff`
  (k3s only in `default`); `zmon`, a fabric member leaf that is no node.

## Runs

| # | Result | Note |
|---|---|---|
| 1 | probe defect, failed at the first H23 step (161 s script) | the stand-in node exporter used `python3`, which the kube nodes lack. Fixed (socat) |
