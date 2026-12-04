# Run Q: the gaps of run P, and the host-services design tried (round 6, follow-up)

- Branch `probes-2026-12-02-q` (from `probes-2026-12-02-k`), suite
  `probe-host-services`: the phases of run P, then Q1 to Q8. Prints only.
  Prototype diff: `run-q.patch`.
- Machines as in run P: `alpha` k3s server (clusterInit, spine), `beta`
  and `gamma` agents (leaves), `mon` a fabric leaf with
  `access = "admin"` and no kube node, `outside` on the underlay LAN.
  Cilium 1.20.5, k3s v1.37.1+k3s1, FRR 10.7.1.
- One boot, passed (`PROBE_HOST_SERVICES_OK`, 580 s). Raw: `run-q-1.txt`.
- Why: the review of round 6 found that run P never traced who drops
  `mon` -> pod, that it disagrees with run M (2026-11-30), and that
  DP-K24 to DP-K26 were proposals without a boot.

## Results

| # | Question | Verdict | Evidence |
|---|---|---|---|
| Q1 | Who drops `mon` -> pod (run P5)? | **the pod guard.** Cilium on the pod's node: `drop (Policy denied by denylist) … identity world-ipv4->…: 192.168.77.9 -> <pod>`, at the pod's link (`bpf_lxc.c`). Every pod, labelled or not, both ports, ICMP, IPv6. No masquerade is involved. | `Q1 cilium drops on beta that name mon`, `Q1 today` |
| Q1 | Does that agree with run M? | **No. Run M's verdict is wrong for 1.20.5.** Run M (Cilium 1.20.3) said "the pod guard does not refuse a non-node fabric leaf". On 1.20.5 it refuses it: a fabric leaf that is no node is `world`. Likely cause of run M's result: upstream issue 49019 (1.20.2 to 1.20.4: a restored endpoint loses its label-selected rules after an agent restart; `cilium-1.20.5.md` §1). Run M's own control failed the same way (a client leaf reached an unlabelled pod, "must be 28", got 0). Not re-run on 1.20.3. | `Q1`; `2026-11-30/run-m-6.txt` line 61 |
| Q2 | The guard with an exception: `ingressDeny: fromCIDRSet 0.0.0.0/0 except <mon>/32` (and `::/0 except <mon>/128`) instead of `fromEntities: world` | **works, and alone it is too wide.** `mon` gets its own identity (`cidr:192.168.77.9/32`) and reaches every pod, every port, ICMP, both families. Controls hold: `outside` still dropped on a labelled and an unlabelled pod; pod to pod and node to pod unchanged. | `Q2 guard with the exception`, `Q2: controls` |
| Q3 | Narrow the scraper by two more deny rules: (a) pods NOT labelled `clan.lol/scrape=true` deny the scraper; (b) every pod denies the scraper on every TCP port except 8080 (port ranges `1-8079`, `8081-65535`), all UDP, ICMP echo | **VERIFIED-VM: exactly the wanted set.** `metrics-*:8080` answers, on the leaf's node (`beta`) and on the spine itself (`alpha`), IPv4 and IPv6. Everything else is dropped: the other port, unlabelled pods, ICMP. All three policies `Valid=True`. No allow rule, so no default deny is switched on (run M's trap). Controls hold. | `Q3 narrowed`, `Q3: controls`, `Q3 cilium drops …` |
| Q3 | Do the rules survive an agent restart (issue 49019)? | **yes on 1.20.5**: the same matrix and controls after every agent restarted (Q5 restarts them). | `Q5 after the agents restarted` |
| Q4 | Only labelled namespaces reach a host service: `egressDeny` to `host`, `remote-node` and `<mon>/32` on TCP 9100, for pods whose pod and namespace lack `clan.lol/host-service=allow` | **VERIFIED-VM.** An unlabelled pod is refused: to another node, to its own node, to `mon`. A pod of the labelled namespace answers on both, and the service sees its pod address. Controls: pod to pod and pod to the API Service still work. | `Q4 egress guard` |
| Q5 | Pods keep their address toward a fabric member (BPF ip-masq-agent, `nonMasqueradeCIDRs` = `10.0.0.0/8` + the fabric loopback pool) | **VERIFIED-VM** (DP-K25): pods on all three nodes reach `mon:9100`; `mon`'s service and a capture on `mon` see the pods' own addresses. `mon`'s firewall row (pod CIDR, port 9100) now matches; port 9101 stays closed. Run P2's failure is gone. | `Q5 client-* -> mon :9100`, `Q5 capture on mon`, `Q5 source mon's service saw` |
| Q5 | Who masqueraded in run P2? | each pod's own node, with the address of the link the packet leaves by (standard Cilium for a destination outside `ipv4-native-routing-cidr`). Run P2's capture held one packet, from a pod on `alpha`; "the spine masquerades transit traffic" was a wrong reading. | `run-p-2.txt` line 38; Q5 |
| Q5 | Pod traffic to the outside after the change | **not answered by this fixture**: `outside` sees the pod's own address before and after. The underlay link of these test nodes is no Cilium device, so nothing masquerades there. Run B (2026-11-30) showed "still masqueraded" with a real uplink device. | `Q5 before`, `Q5 after` |
| Q6 | A host reaches a Kubernetes Service | a kube node's host reaches a ClusterIP (server and agent). `mon` does not (`rc=7`, no route): a member that is no node uses a private LoadBalancer address (run M probe 21). | `Q6 …` |
| Q7 | `mon` scrapes node targets through one node-firewall row (`ip saddr <mon> tcp dport { 9100, 10250 }`) | **VERIFIED-VM**: 9100 answers and sees `mon`'s loopback; the kubelet answers 401 (reached; it wants a token). Controls: 9101 dropped, the API port 6443 dropped, a node without the row dropped. | `Q7 …` |
| Q8 | Can a node be narrowed to declared pod ports (DP-K26)? `ingressDeny` from `host` and `remote-node` on every TCP port except 8080 | **possible, and it breaks kubelet probes on a denied port.** Another node and the pod's own node are refused on 8081; pod to pod on 8081 still works. The pod whose readiness probe uses 8081 went `Ready=False`; the one probed on 8080 stayed Ready. Kubelet probes are `host` traffic. | `Q8 a node narrowed to 8080` |

## What it means

1. **A scraper outside the cluster needs the pod guard to know it.**
   Routes and fabric contracts (run M) are not enough: the guard denies
   it as `world`. DP-K20's mechanism text ("not the pod guard, it admits
   fabric members") is wrong and is corrected.
2. **The safe form is deny rules only, rendered together** (Q2 + Q3):
   the guard's exception for the scraper, the rule that keeps it off
   unlabelled pods, and the rule that keeps it off undeclared ports.
   The exception alone opens every pod to the scraper, so the three
   must never be applied apart.
3. **It works on the spine's own pods too** (Q3, `metrics-alpha`).
   Run M's port filter in the spine's netfilter chain is not needed for
   pods. Cilium enforces at the pod's link on every node.
4. **Pods to a host service has two gates that both held:** the host's
   firewall row (who may arrive, by pod CIDR and port) and an egress
   deny in the cluster (which namespaces may leave). Together they give
   what one row could not: a namespace filter (R6-7).
5. **DP-K25 holds:** with the fabric loopback pool in the
   non-masquerade ranges a member sees the pod's address.
6. **DP-K26 (narrow the nodes) is possible but risky:** the kubelet
   probes from `host`. A rule for `host` must allow every probe port of
   every pod. Recommendation in `specs/host-services.md` §6: do not
   build it for `host`.

## Not run

- A scraper with `access = "member"` (no pod routes): `mon` was `admin`.
  Run M's route and contract layers (on 1.20.3) plus Q2 and Q3 were not
  booted together.
- rke2. The policies are Cilium's; no distro part is expected.
- The guard as a file on every node (`static-cnp-path`, DP-K10) with
  the exception: this branch has the guard as an API object only.
- IPv6 for Q4, Q5 and Q7 (IPv4 only). Q2 and Q3 ran both families.
- `remote-node` narrowed alone (Q8 denied `host` and `remote-node`
  together).

## Probe defects

- Q5's control (pod to `outside`) cannot show a masquerade in this
  fixture (see the table).
- `Q1 beta's identity list for mon` is empty before any policy names
  the address; the ipcache line beside it is the answer (`identity=9`,
  `world-ipv4`).
