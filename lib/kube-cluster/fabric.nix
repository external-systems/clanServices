{lib}: {
  adjacencyKey = instanceName: a: b: "${instanceName}:${
    lib.concatStringsSep ":" (
      lib.sort builtins.lessThan [
        a
        b
      ]
    )
  }";

  adjacencyName = key: "rf${builtins.substring 0 13 (builtins.hashString "sha256" key)}";

  # DP-F16 (T22): a fabric link's MTU is the underlay MTU minus 80, the
  # most WireGuard adds (IPv6 40, UDP 8, WireGuard 32). It was 96; the
  # 16 bytes go to the pods (`podMtu`).
  adjacencyMtu = underlayMtu: lib.max 1280 (underlayMtu - 80);

  # The pod MTU sits 16 bytes under the smallest link MTU: Cilium's BPF
  # host routing drops a packet from a pod that is within 10 bytes of
  # the link MTU (its FIB check; probe L: the real limit was 1394 at
  # 1404, with no ICMP error back). Never under the IPv6 minimum.
  podMtu = linkMtu: lib.max 1280 (linkMtu - 16);
}
