# The sizes the cluster's links and pools are bound by.
{lib}: {
  # The pod MTU sits 16 bytes under the link's (DP-F16): Cilium's BPF host
  # routing drops a packet from a pod that is within 10 bytes of the link
  # MTU (its FIB check; probe L: the real limit was 1394 at 1404, with no
  # ICMP error back). Never under the IPv6 minimum.
  podMtu = linkMtu: lib.max 1280 (linkMtu - 16);

  # DP-F5, R1: the LoadBalancer addresses a cluster's private pools may
  # hold, per family, and its public pools. Each address in use is one
  # route on a node's BGP session.
  serviceRouteBudget = 1024;

  # The addresses of a block, capped at `cap` (an IPv6 /64 would
  # overflow an integer).
  blockSize = cap: prefix: let
    pow = n:
      if n == 0
      then 1
      else 2 * pow (n - 1);
    hostBits =
      (
        if lib.hasInfix ":" prefix
        then 128
        else 32
      )
      - lib.toInt (lib.last (lib.splitString "/" prefix));
  in
    if hostBits >= 30
    then cap + 1
    else lib.min (cap + 1) (pow hostBits);
}
