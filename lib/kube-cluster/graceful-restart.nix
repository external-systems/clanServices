# SPEC.md D80: how long FRR keeps the routes of the node's own Cilium
# agent while that agent restarts, in seconds. One value for both
# sides: Cilium advertises it as its restart time
# (`gracefulRestart.restartTimeSeconds`) and FRR uses it as
# `stalepath-time`. FRR drops a restarting peer's routes at the smaller
# of the two, so they must not differ.
#
# 300: an rke2 server's agent needed 117 s to bring its session back in
# an upgrade (`rke2-cilium-upgrade`). Keeping the routes is safe: the
# peer is the node's own agent, and its pods forward without it (eBPF).
# When the node dies its FRR dies too, and the entries' sessions
# withdraw the routes.
300
