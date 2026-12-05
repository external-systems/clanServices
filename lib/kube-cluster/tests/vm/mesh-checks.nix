# Shared ClusterMesh checks of the mesh suites (DP-K8): Python, put into
# the test script of <distro>-clustermesh, -clustermesh-nodeport and
# -clustermesh-selective.
#
# `cilium clustermesh status | grep <peer>` is not enough: the agents
# can show the peer while KVStoreMesh, which caches the peers' state for
# them, is not connected (run B of 2026-11-30: "All 2 nodes connected"
# beside "0/1 remote clusters ready"). These checks read KVStoreMesh in
# EVERY clustermesh-apiserver replica, and Cilium's own summary.
''
  def kvstoremesh_status(machine):
      """{pod: the `kvstoremesh-dbg status` text of its kvstoremesh container}."""
      pods = machine.succeed(
          "kubectl -n kube-system get pods -l k8s-app=clustermesh-apiserver "
          "--field-selector status.phase=Running -o jsonpath='{.items[*].metadata.name}'"
      ).split()
      assert pods, f"{machine.name}: no running clustermesh-apiserver pod"
      return {
          pod: machine.execute(
              f"kubectl -n kube-system exec {pod} -c kvstoremesh -- clustermesh-apiserver kvstoremesh-dbg status 2>&1"
          )[1]
          for pod in pods
      }


  def kvstoremesh_diagnose(machine):
      """What a failed connection leaves behind: the kvstoremesh logs,
      the remote config it reads, the Service and the drops on 2379."""
      for label, cmd in [
          ("kvstoremesh logs", "kubectl -n kube-system logs deploy/clustermesh-apiserver -c kvstoremesh --tail=40"),
          ("kvstoremesh remote config", "kubectl -n kube-system get secret cilium-kvstoremesh -o json | jq -r '.data | to_entries[] | .key + \": \" + (.value | @base64d | split(\"\\n\") | map(select(test(\"endpoints|^-\"))) | join(\" \"))'"),
          ("mesh Services", "kubectl -n kube-system get svc clustermesh-apiserver -o wide; kubectl -n kube-system get svc clustermesh-apiserver -o jsonpath='{.spec.loadBalancerSourceRanges}'"),
          ("mesh pods", "kubectl -n kube-system get pods -l k8s-app=clustermesh-apiserver -o wide"),
          ("drops toward 2379", "timeout 25 kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg monitor --type drop 2>&1 | grep -E ':2379|2379 ' | head -n 12; true"),
          ("policy verdicts on 2379", "timeout 15 kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg monitor --type policy-verdict 2>&1 | grep 2379 | head -n 8; true"),
          ("masquerade list", "kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg bpf ipmasq list 2>&1 | head -n 20"),
      ]:
          observe(f"{machine.name}: {label}", machine, cmd)


  def kvstoremesh_ready(machine, peers):
      """Every replica reports every peer ready, and no other."""
      wanted = len(peers)
      for pod, text in kvstoremesh_status(machine).items():
          if f"{wanted}/{wanted} remote clusters ready" not in text:
              return False
          if any(f"{peer}: ready" not in text for peer in peers):
              return False
      return True


  def assert_kvstoremesh(machine, peers, hold=180, limit=300, summary=True):
      """KVStoreMesh connects to exactly `peers` in every replica, and stays
      connected for `hold` seconds (run B saw it drop back after minutes
      when a policy denied the peer by identity). Cilium's summary says
      the same: every node and every KVStoreMesh replica connected."""
      peers = list(peers)
      import time as _mesh_time

      took = None
      deadline = limit
      begin = _mesh_time.time()
      while _mesh_time.time() - begin < deadline:
          if kvstoremesh_ready(machine, peers):
              took = round(_mesh_time.time() - begin, 1)
              break
          _mesh_time.sleep(5)
      if took is None:
          for pod, text in kvstoremesh_status(machine).items():
              print(f"KVSTOREMESH {machine.name} {pod}:\n{text}")
          kvstoremesh_diagnose(machine)
      assert took is not None, f"{machine.name}: KVStoreMesh did not report {peers} ready in {limit} s"
      # cilium-cli cannot read a mesh Service without an address
      # (node-port exposure): there the replicas' own status is the proof
      if summary:
          text = machine.succeed("timeout 150 cilium clustermesh status --wait --wait-duration 120s 2>&1")
          print(f"CLUSTERMESH STATUS {machine.name}:\n{text}")
          assert "KVStoreMesh is enabled" in text, f"{machine.name}: KVStoreMesh is not enabled:\n{text}"
          assert "not connected" not in text, f"{machine.name}: cilium clustermesh status reports a replica or node not connected:\n{text}"
          for peer in peers:
              assert peer in text, f"{machine.name}: {peer} is not in cilium clustermesh status"
      checks, kept = 0, 0
      begin = _mesh_time.time()
      while _mesh_time.time() - begin < hold:
          checks += 1
          kept += kvstoremesh_ready(machine, peers)
          _mesh_time.sleep(10)
      print(f"KVSTOREMESH {machine.name}: {peers} ready after {took} s, then {kept} of {checks} checks over {hold} s")
      assert kept == checks, f"{machine.name}: KVStoreMesh dropped a peer during the hold: {kept} of {checks} checks ready"
''
