# F: pkgs as consumed, and documentation drift (review 2026-12-08)

Reviewer F. Tree: clanServices `a3e7653` (worktree `review-2026-12-08`),
org-pkgs `e1da08d`. Read-only: local `nix eval`, grep, `gh api` for
upstream releases. No VM runs, no remote builds.

## Scores

| Area | Score | Why |
| --- | --- | --- |
| pkgs as an upstream | 72 | Good pin hygiene. Images are digest-pinned with a per-arch NAR hash. A freshness check keeps each committed manifest byte-equal to a new render. An airgap completeness check, a k3s/rke2 parity check and a support-window warning exist. clanServices reads the rendered ConfigMap back (`validateBundle`), so most safety values set in pkgs cannot change without notice. Points lost: the distro runtimes are two patches behind and miss a high-severity runc fix. dhcpcd misses a hardening release. Cilium's Kubernetes support list contains a minor that upstream does not list, which hides the D34 warning. Hubble Relay serves plaintext to every pod. The airgap completeness regex only sees `quay.io/cilium`. The repo also mixes workstation inputs into the artifact authority. |
| docs and usability | 58 | There is a lot of documentation and most of it is accurate: area docs, the upstream-facts gate, READMEs with a quick start that is tested. Points lost: SPEC.md (the index) still describes Node IPAM, five delivery modes and `distroDefaults`, and does not index three area specs. Suite and decision counts disagree in five places. The slides and the networking page still show removed pool kinds. A new operator finds no end-to-end inventory (netif, fabric, cluster, public pool, edge), no option reference and no troubleshooting page. |

## Findings

### F1: The k3s and rke2 pins are two patches behind and miss a high-severity runc fix

- Aspect: security. Severity: high. Confidence: high.
- Evidence: `pkgs/pkgs/rke2/versions/1_37.nix:15` `rke2Version = "1.37.1+rke2r1"`. k3s comes from the pinned nixpkgs (2026-10-27): `nix eval .#lib.versions` gives `k3s v1.37.1+k3s1`, 1.36.5 and 1.35.9. Upstream on 2026-12-02 released k3s and rke2 `v1.37.3`, `v1.36.7` and `v1.35.11`. The runc releases of 2026-11-12 (v1.4.4, v1.5.3) fix "a high-severity vulnerability (CVE-2026-119101)": a malicious image with crafted symlinks (GHSA-g2c3-j8g3-7gpw). k3s v1.37.3 ships runc v1.5.3 and rke2 v1.37.3 ships runc v1.4.4. The rke2 v1.37.2 notes also mention Go security rebuilds. nixos-unstable (2026-12-01) carries only k3s 1.37.2, 1.36.6 and 1.35.10, so a nixpkgs bump alone does not fix this.
- Why: D34 promises "latest patch each", and the overlay comment says so too (`overlays/kubernetes.nix:6`, `flake-parts/lib.nix:6`). Both are now false. The fleet runs day-2 third-party images, and a container escape through runc is in scope.
- Fix (pkgs): move all three rke2 tables to 1.37.3, 1.36.7 and 1.35.11. Add local k3s version tables like the rke2 ones, because nixpkgs is behind. Bump nixpkgs in the same PR. Then `nix flake update org-pkgs` and `sync-locks` in clanServices, and update the upstream-facts versions table (`checks.version-gate` will require it). Optional: add a check or a scheduled job that compares the pins with the GitHub release list. Today nothing reports a lag.

### F2: Hubble Relay serves the mesh's flows in plaintext to every pod (on k3s)

- Aspect: security. Severity: medium. Confidence: medium-high.
- Evidence: `manifests/cilium/1.20.5.yaml:425-435` has `listen-address: :4245` and `disable-server-tls: true`. The Service `hubble-relay` is a ClusterIP on port 80 (line 1281). `values.nix` sets `hubble.relay.tls.client` but not `hubble.relay.tls.server`. D96 and hostile K29 prove only that the agent's port 4244 refuses a pod without the client certificate (`hostile.nix:1500-1506`). Relay holds that client certificate and re-serves every node's flows, mesh-wide (D96), with no authentication. clanServices adds no policy in front of Relay or the UI. The rke2 CIS profile's kube-system NetworkPolicy blocks this by accident, but k3s and non-CIS rke2 have no such policy.
- Why: any workload pod can read DNS names, HTTP paths and methods, and peer identities of every cluster in the mesh group. This works around the K29 guarantee: Relay acts as a confused deputy.
- Fix: in pkgs, set `hubble.relay.tls.server.enabled = true` with an `existingSecret` and mTLS (`hubble.relay.tls.server.mtls`), and give the UI a client certificate. Or, in clanServices, render a guard CNP in kube-system that admits ingress to `hubble-relay` only from `hubble-ui` and from members (the admin path). Add a K29b hostile verdict: a pod gets no flows from `hubble-relay:80`, and the UI is the control.

### F3: Cilium `k8sMinors` lists 1.37, which upstream Cilium 1.20 does not support, so the D34 gate never warns

- Aspect: safety/stability. Severity: medium. Confidence: high.
- Evidence: `pkgs/pkgs/cilium/versions.nix:24` `k8sMinors = ["1.33" "1.34" "1.35" "1.36" "1.37"]`. The Cilium v1.20 compatibility page lists "1.33, 1.34, 1.35, 1.36" (docs.cilium.io/en/v1.20/network/kubernetes/compatibility/). The distro default is 1.37 (`overlays/kubernetes.nix:36`, `rke2 = final.rke2_1_37`).
- Why: the support-window warning (`flake-parts/lib.nix:44-49`) exists to flag exactly this risk. The data is wrong, so the default cluster runs on an untested pairing and nothing says so.
- Fix (pkgs): set `k8sMinors` to the upstream list. Either accept the warning (it is designed as accepted risk) or make clanServices default to 1.36 until Cilium lists 1.37. Record the choice in D34.

### F4: dhcpcd 10.5.3 (2026-11-30) is a hardening release for packet parsing, and dhcpcd_latest is pinned at 10.5.2

- Aspect: security. Severity: medium. Confidence: medium (no CVE ids published).
- Evidence: `overlays/ifstate.nix:44` `version = "10.5.2"`. The 10.5.3 notes include "DHCP: in dhcp_handlebootp, check that the bootp struct fits", "Improve IP/UDP validation for raw messages", "auth: fix serial number arithmetic for replay detection", "auth: Fix potential Reconfigure Key Leak", "privsep: avoid hangup on invalid control messages", and "Filter route messages for tables dhcpcd ignores, so foreign-table churn can't overflow netlink". That last fix matters on hosts where FRR and Cilium change other routing tables.
- Why: netif runs `dhcpcd_latest` on untrusted links (cloud uplinks, home WAN). These are parser bounds fixes on attacker-reachable input.
- Fix (pkgs): bump `dhcpcd_latest` to 10.5.3. clanServices: update the versions table and run `netif-dhcp` in the next full run.

### F5: IfState is pinned at 2.5.1, and 2.5.2 to 2.5.4 are out (the 2.5.4 IFB fix is relevant to host-tuning CAKE)

- Aspect: design/stability. Severity: low. Confidence: medium.
- Evidence: `overlays/ifstate.nix:5` `tag = "2.5.1"`. Codeberg releases: 2.5.2 and 2.5.3 (2026-10-29, schema fixes and a nix build fix) and 2.5.4 (2026-12-07, "link: fix IFB creation for traffic shaping"). "IfState 2.5.1" is written into D61, AGENTS.md, SPEC.md and seven docs pages as a standing rule.
- Why: patch releases are bug-fix only. Writing the exact patch number into a decision turns every patch bump into a documentation change, and invites staying on old patches. If `host-tuning` ever shapes ingress (IFB), 2.5.1 is broken there.
- Fix: pkgs bumps to 2.5.4 (and the dhcpcd/iproute2 substitutions are checked again). clanServices: make D61 and the prose say "IfState 2.5.x". Keep the exact patch only in the upstream-facts versions table, which the gate enforces.

### F6: The airgap completeness check only sees `quay.io/cilium` images

- Aspect: safety (airgap correctness). Severity: low. Confidence: high.
- Evidence: `flake-parts/components/cilium.nix:132` `grep -o 'quay\.io/cilium/[^"]*' ${committed version}`.
- Why: if a chart bump or a values change adds an image from another registry (`docker.io`, `ghcr.io`, a certgen or busybox init container), the check passes, the airgap set lacks it, and an airgapped node stalls on a pull at boot. clanServices' `imageless` check only tests that an image is non-empty.
- Fix (pkgs): extract every `image:` value (`grep -oE 'image: "?[^" ]+'`) and require each one to be digest-pinned (`@sha256:`) and present in the release's set.

### F7: clanServices' bundle invariants do not check the static-policy directory, so the fail-closed property can change in pkgs unnoticed

- Aspect: safety. Severity: low-medium. Confidence: high.
- Evidence: `values.nix` uses `static-cnp-path` with a hostPath of `type = "Directory"`, mounted read-only. The comment says "on a node without it the agent pod does not start ... (closed, not open)". `lib/kube-cluster/bundle.nix:346-516` checks about 30 ConfigMap and DaemonSet facts, but none of them is `static-cnp-path`, the volume type or `readOnly`. grep finds `static-cnp` nowhere in `lib/`.
- Why: the disk-based guard policies (DP-K guards that survive API deletion) depend on this. If pkgs moved to `DirectoryOrCreate`, a node without the directory would run pods with no guard policies (fail-open), and every eval gate would stay green.
- Fix (clanServices): add a `validateBundle` check: `cmData."static-cnp-path" == ciliumLib.staticPolicyPath`, plus a cilium DaemonSet volume `static-cnp` with `hostPath.type == "Directory"` and a mount with `readOnly = true`. Also add `hubble-redact-http-headers-deny` containing Authorization and Cookie (D96 promises it, and the check only reads `hubble-redact-enabled`).

### F8: The vm-test runner is honest about PARTIAL and CACHED in its text, but its exit status says "pass" for both on a single suite

- Aspect: design (test honesty). Severity: low. Confidence: high.
- Evidence: `flakeModules/vm-tests.nix:359-362` documents "PARTIAL ... single test exits 0, --all exits 1". `run_build` returns the Nix status, so a CACHED result also exits 0. `--all` ends with status 0 when every suite is CACHED (lines 729-736 only fail on `FAIL*`/`PARTIAL*`). AGENTS.md says "The exit status is the result" and "a CACHED result booted nothing and is not a pass of this run".
- Why: an agent that trusts the exit status (as AGENTS.md tells it to) can record a pass of a partial suite, or a "full run" in which nothing booted.
- Fix (pkgs): exit 3 for PARTIAL on a single suite. Add `--require-fresh` (or make `--all` without `--rebuild` print a "N CACHED, nothing booted" line and exit non-zero when every result is CACHED). The pass/fail logic itself is sound: the Nix exit status, a "test script finished" check, the PHASE SKIPPED check, rerun alone only for suites that shared the machine, and `--resume` bound to the derivation.

### F9: The SPEC.md index is out of date on the load-balancer design and skips three area specs

- Aspect: usability. Severity: medium. Confidence: high.
- Evidence: `SPEC.md:138-140` says "Node IPAM for classless LoadBalancer Services (D41). Explicit pools with five delivery modes (D8)". `SPEC.md:190` (invariant 6) says "classless Services use Node IPAM". `SPEC.md:125-126` says "`distroDefaults.enable` ... `true` restores stock distro add-ons. [built]". `SPEC.md:257` mentions "Traefik under `distroDefaults` excepted". `SPEC.md:12` says "D1 to D81". The truth: D41 is superseded by T14 (LB-IPAM only, `nodeIPAM.enabled = false` in pkgs and checked in `bundle.nix:425`). D8 has two delivery modes. D42 says `distroDefaults` is removed (`eval-tests.nix:1444`). Decisions go to D101. `edge-ecmp.md`, `floating-ip.md` and `host-services.md` are not in the index, yet SPEC.md calls itself "the index. It says which file to read".
- Why: SPEC.md is the first file both agents and people read. Its §3.2 and §4 describe a load-balancer design that was removed, and the owner's edge-ECMP target has no entry in it.
- Fix (clanServices): rewrite §3.2 bullet 2 and invariant 6 from T14 and D8. Delete the `distroDefaults` lines. Change "D1 to D81" to "D1 to D101". Add rows for `specs/edge-ecmp.md`, `specs/floating-ip.md` and `specs/host-services.md`. Optionally, add a nix-unit or spec check that every `specs/*.md` is linked from SPEC.md.

### F10: No end-to-end operator path: no worked fleet inventory, no option reference, no troubleshooting page

- Aspect: usability. Severity: medium. Confidence: high.
- Evidence: `documentation/docs/guides/` holds day-2-gitops, airgap, upgrades and secrets only. Each service has a fragment (`services/k3s/README.md` quick start, the `services/edge.md` inventory). No page shows the owner's target in one place: netif underlay, a routed-fabric with spines and leaves, a k3s or rke2 cluster, a private and a `public = true` pool (no `pools` Nix example appears anywhere in the docs; grep finds only the prose "a pool with `public = true`"), and an edge border with a backend. The generic README example uses `roles.<role>`. No options reference is generated from the clan service interfaces. No page answers "BGP session down", "LB address pending", "agent pod not starting: /var/lib/clan-cnp missing", "netif guard rolled back" or "bundle invariant violation".
- Why: the owner's question was whether an operator can deploy fabric, cluster and edge from the docs alone. Today they cannot without reading `cluster-interface.nix` and the eval tests.
- Fix (clanServices): add `guides/first-fleet.md`. Its inventory should be evaluated by a nix-unit test, as `test_readmeQuickStart` already does: 2 spines, 2 leaves, 1 k3s cluster, pools `fabric` and `web-public`, 1 edge border, plus a Service YAML. Generate an options page per service from the role interfaces (clan-core has `clanLib` docs helpers, or use `lib.optionAttrSetToDocList`) through org-pkgs docs. Add `reference/troubleshooting.md` keyed by the eval-error and invariant messages, which are already good sentences.

### F11: Suite and decision counts disagree across five files

- Aspect: usability. Severity: low. Confidence: high.
- Evidence: there are 52 registered suites (`nix eval .#legacyPackages.x86_64-linux.vmTests --apply builtins.attrNames`, including `host-tuning` and `suite-kernel`). The files say otherwise: AGENTS.md:110 "51 in all"; specs/testing.md:21 "51 suites" (and §4 has no `host-tuning` row); docs/reference/testing.md:31 "57 in all"; slides.md:665 "57 in all"; decisions.md:107 (D66) "57 suites"; README.md "the 24 VM suites". The decision ranges also disagree: decisions.md:28 and docs/decisions/index.md:10 say "D1 to D98", while rows go to D101, and docs/decisions/index.md has no row for D99, D100 or D101.
- Fix (clanServices): write the count in one place only (specs/testing.md, derived from `vm-test --list`), and have the other files say "see `vm-test --list`". Add `host-tuning` to testing.md §4. Add D99 to D101 to the docs decision index.

### F12: The artifact authority also carries workstation tooling

- Aspect: design/supply-chain. Severity: low. Confidence: medium.
- Evidence: clanServices' `flake.lock` pulls `llm-agents`, `zen-browser`, `nix-vscode-extensions`, `bun2nix` and `moscripts` through org-pkgs. `overlays/default.nix` composes the `odoo` overlay into `overlays.default`, which clanServices applies in `checks.version-gate` (`flake-parts/spec-checks.nix:15`) and re-exports to consumers.
- Why: a networking and Kubernetes consumer locks and audits inputs it never uses. A broken desktop input can block `nix flake update org-pkgs`, and a consumer of `clanServices.overlays.default` gets `odoo19` replaced.
- Fix (pkgs): split `overlays.default` into `overlays.platform` (kubernetes, ifstate, dhcpcd) and the tooling and odoo overlays. Have clanServices apply and re-export only the platform overlay. Longer term, move the workstation inputs to a flake under `devenv/` or a separate repo so that services consumers do not lock them.

## Checked and fine

- Cilium 1.20.5 is the newest 1.20 patch (2026-11-17) and carries the go-jose, x/crypto, x/net and gopacket security bumps. FRR 10.7.1 and Jool 4.1.15 are the newest releases. Hubble UI 0.13.6 is the chart default (0.13.7 is out, which is a minor point).
- CoreDNS 1.14.7 holds every CoreDNS advisory fix (the latest is patched in 1.14.7). 1.15.0 adds only Go stdlib CVE fixes, so bump it with F1.
- The Cilium profile is coherent for the target: native routing, `autoDirectNodeRoutes = false` (FRR owns routes), multi-pool, KPR plus socket LB, BPF host routing, netkit with iptables TPROXY for L7, BGP CP v2 with LB-IPAM only, maglev, the bandwidth manager with BBR, XDP off (D99), the CT clock and per-CPU pools (D100), deterministic TLS (no chart certificates), and redaction. Each safety-relevant key except F7's is read back by `validateBundle`.
- Supply chain: every fetcher is hash-pinned (fetchurl chart, pullImage digest plus NAR hash, fetchFromCodeberg, fetchFromGitHub, the rke2 image tarballs). `fetchOciChart` is a fixed-output derivation. No unpinned `builtins.fetch*`.
- The upstream-facts versions table equals the pins (`checks.version-gate`), and `config-clean.nix` covers all 12 services. Its deny list copies the org list by hand (no regex for "does not exist"), which is a small drift risk.

## Drift list

| File:line | What is wrong | What is true |
| --- | --- | --- |
| SPEC.md:12 | "D1 to D81" | D1 to D101 |
| SPEC.md:10 (index table) | No row for `specs/edge-ecmp.md`, `specs/floating-ip.md`, `specs/host-services.md` | These are the area specs of edge, floating-ip and monitoring |
| SPEC.md:125-126 | `distroDefaults.enable` ... `[built]` | Removed (D42, DP-K12; `eval-tests.nix:1444`) |
| SPEC.md:138-140 | "Node IPAM for classless LoadBalancer Services (D41) ... five delivery modes (D8)" | LB-IPAM pools only (T14, DP-K21); two delivery modes, `node-bgp` and `shared-bgp` (D8) |
| SPEC.md:190 | Invariant 6 "classless Services use Node IPAM" | A Service that names no pool gets no address |
| SPEC.md:257 | "stock distro Traefik under `distroDefaults` excepted" | No exception; there is no option |
| SPEC.md:313-315 | Cilium bullet lists "Node IPAM" as a feature the specs depend on | Node IPAM is off and checked off |
| documentation/docs/reference/upstream.md:31-38 | "Fabric-wide reachability of Node-IPAM Service addresses ... and `defaultLBServiceIPAM=nodeipam` are project decisions (D41)" | D41 is superseded; `defaultLBServiceIPAM = "lbipam"`, `nodeIPAM.enabled = false` |
| documentation/docs/architecture/networking.md:238-244 | "Three delivery modes" including `floating` as a pool delivery | Two pool deliveries; a floating address is an edge entry moved by `floating-ip` (D8, DP-K22, `cluster-interface.nix:145-152`) |
| documentation/slides/slides.md:410 | `node-fate-bound` card, "per machine" | Removed in part 2 (D8, DP-K21) |
| documentation/slides/slides.md:420 | "one of five delivery modes" | Two |
| documentation/slides/slides.md:665 | "57 in all" | 52 suites |
| documentation/docs/reference/testing.md:31 | "(57 in all)" | 52 |
| specs/decisions.md:107 (D66) | "57 suites" | 52 |
| AGENTS.md:110 | "51 in all" | 52 (host-tuning added in #69) |
| specs/testing.md:21, §4 | "51 suites"; no `host-tuning` row | 52; `host-tuning` HT01 to HT20 (D101) |
| README.md (Development block) | "`vm-test --list` # the 24 VM suites" | 52 |
| README.md (Services list) | Lists 8 entries; no `modes`, `edge`, `floating-ip`, `monitoring`, `host-tuning` | 13 public services |
| specs/decisions.md:28, :38; documentation/docs/decisions/index.md:10 | "D1 to D98" | D1 to D101; docs index has no D99 (no XDP), D100 (CT tuning), D101 (host-tuning) |
| specs/decisions.md:160 (H10) | Proof cites `specs/target-design.md` as if it were in the tree | Only in git `07b4427` |
| documentation/docs/guides/airgap.md:24-26 | "A clean-public-fetch proof ... part of the artifact checks" | No such check in pkgs (`flake-parts/checks.nix` holds only `k8s-version-parity-*`; Cilium has freshness and completeness) |
| documentation/docs/guides/airgap.md:11-12 and pkgs `overlays/kubernetes.nix:6`, `flake-parts/lib.nix:6` | "latest patch each" / "ships exactly the latest patches" | Two patches behind (F1) |
| services/k3s/README.md, services/rke2/README.md "Who reaches what" | Port table omits 4244 (Hubble peer: pod ranges of every cluster in the mesh group, D96) and the tier A metrics ports 9962 to 9965 | `lib/kube-cluster/firewall.nix:70`; `docs/services/monitoring.md:48-51` |
| documentation/docs/services/k3s.md "Status" (and rke2.md) | Lists single, v6only, ha, decider, data-plane, hostile and the clustermesh suites | Also `-edge`, `-cilium-upgrade`, `-clat`, `k3s-modes`, `k3s-frr-failure`, `rke2-cis` |
| specs/kube.md:282 | "Cilium 1.20.3 etcd listens on IPv4" | Pinned 1.20.5 (the fact may still hold; say which version it was verified on) |
| pkgs `pkgs/cilium/versions.nix:24` | `k8sMinors` includes "1.37" | Cilium v1.20 lists 1.33 to 1.36 (F3) |
