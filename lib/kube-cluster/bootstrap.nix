# The bootstrap-apply oneshot (D40). Renders the bundle into a clan-owned
# etc path (NEVER the distro's watched manifests dir — §6.12) and a systemd
# oneshot on the clusterInit node ONLY (the one writer) that waits for
# local apiserver health and applies the bundle via SSA at every start of
# that server and on every deploy that changes it, then prunes the
# labelled objects it applied before that the bundle no longer has (D40,
# revised round G11). SSA is a no-op when the cluster state already
# matches, so re-running (boots, retries) is safe. The bundle carries the
# guard copy; the guards unit of every server (mkGuardsKeeper) restores
# from it.
#
# The Cilium CRDs are created by the cilium operator at runtime (the chart
# ships no crds/ dir): the unit applies the non-CR documents, waits until
# the CRDs are Established, then applies the custom resources.
{lib}: let
  writerLease = instanceName: {
    name = "clan-writer-${instanceName}";
    namespace = "kube-system";
  };
in {
  inherit writerLease;

  # The digest-alias oneshot (D26/D40 airgap). The bundle references every
  # image digest-pinned (repo:tag@digest — the artifact invariant), but
  # tarball preloads (services.k3s.images / rke2's images dir) register
  # only repo:tag, and containerd's CRI looks digested references up under
  # the canonical name@digest form — offline, every pinned pod would
  # ImagePullBackOff. Tagging each preloaded image under its name@digest
  # alias makes the CRI lookup resolve (probe-verified: crictl inspecti
  # succeeds for tag@digest, name@digest, and fqdn forms once the alias
  # exists). Runs on every node after the distro runtime is up; retries
  # until all preloaded sources are tagged (import finishes inside distro
  # startup, so the source tag may land a few seconds after us).
  mkImageDigestAliases = {
    pkgs,
    instanceName,
    # the distro's runtime unit: "k3s.service" / "rke2-server.service" /
    # "rke2-agent.service"
    runtimeUnit,
    # the pinned image triples matching the bundle's references:
    # [ { repo, tag, digest } ]
    images,
  }: let
    unitName = "kube-cluster-${instanceName}-image-digest-aliases";
    ctr = "${pkgs.containerd}/bin/ctr --address /run/k3s/containerd/containerd.sock --namespace k8s.io";
    aliasOf = img: {
      source = "${img.repo}:${img.tag}";
      alias = "${img.repo}@${img.digest}";
    };
    aliases = map aliasOf images;
  in {
    systemd.services.${unitName} = {
      description = "Tag preloaded ${instanceName} images with their name@digest aliases (offline digest refs)";
      wantedBy = ["multi-user.target"];
      after = [runtimeUnit];
      # The runtime is enough — no requires: a node whose distro service
      # failed has no containerd to tag into anyway.
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 5;
        ExecStart =
          # passthru.aliases pins the rendered alias set for eval tests
          # (the script text itself is not eval-inspectable).
          (pkgs.writeShellScript unitName ''
            set -euo pipefail
            i=0
            while [ "$i" -lt 120 ]; do
              # The containerd socket appears inside the distro runtime's
              # startup (after=k3s.service only orders on process start);
              # a ctr failure here just means "not yet" — treat as pending.
              names=$(${ctr} images list -q 2>/dev/null || true)
              pending=0
              ${lib.concatMapStringsSep "\n" (a: ''
                if ! printf '%s\n' "$names" | ${pkgs.gnugrep}/bin/grep -Fxq '${a.alias}'; then
                  if printf '%s\n' "$names" | ${pkgs.gnugrep}/bin/grep -Fxq '${a.source}'; then
                    ${ctr} images tag --force '${a.source}' '${a.alias}' || pending=1
                  else
                    pending=1
                  fi
                fi
              '')
              aliases}
              if [ "$pending" -eq 0 ]; then
                exit 0
              fi
              i=$((i + 1))
              ${pkgs.coreutils}/bin/sleep 5
            done
            echo "${unitName}: timed out waiting for preloaded images to appear" >&2
            exit 1
          '').overrideAttrs
          (_: {
            passthru = {
              inherit aliases;
            };
          });
      };
    };
  };

  # The bundle writer (D40; item 3, owner 2026-12-05; R23, owner
  # 2026-12-08): ONLY the clusterInit server applies and prunes the
  # bundle. Every other server keeps and proves the guards from the copy
  # the writer stored in the cluster (mkGuardsKeeper below), never from
  # its own generation, so a server on an older generation never puts an
  # old object back over a new one, nor brings back one the writer pruned.
  #
  # Cilium, its BGP and LB-IPAM objects and the guards are always
  # Nix-owned (D43): the writer applies at its start, on every deploy that
  # changes the bundle, and on a repair timer, so a hand edit of
  # `cilium-config` or of a BGP object is put back within one tick. Server-
  # side apply with force: an unchanged bundle changes nothing (no agent
  # restarts).
  #
  # The writer Lease (`kube-system/clan-writer-<instance>`): the writer
  # applies only while the Lease is free, expired or its own, and renews
  # it at each apply. Held by another server: `WRITER CONFLICT`, nothing
  # applied. So a move of `clusterInit` has one writer at a time: the old
  # writer releases the Lease when its units stop (deploy it first), or
  # the Lease expires.
  mkBootstrapApply = {
    pkgs,
    # the node's NixOS config: the unit re-runs when the DEPLOYED bundle
    # file changes, whatever put it there (restartTriggers below)
    config,
    instanceName,
    # unit name prefix, e.g. "k3s" -> k3s-<instance>-bootstrap-apply
    namePrefix,
    # the distro's server unit: "k3s.service" / "rke2-server.service"
    serverUnit,
    # the distro's admin kubeconfig (loopback apiserver endpoint):
    # /etc/rancher/k3s/k3s.yaml / /etc/rancher/rke2/rke2.yaml
    kubeconfigPath,
    # the rendered bundle (derivation or path); it holds the guard copy
    # (bundle.nix guardCopy), so the apply stores it
    bundle,
    # this server's node name: the Lease holder's identity
    nodeName,
    # the repair interval and the Lease's duration (three intervals)
    repairInterval ? 300,
    # Kinds that are custom resources although their group ends in
    # `k8s.io` (VolumeSnapshotClass), each with the CRD to wait for:
    # kind -> CRD name. The rule below cannot see them, nor spell their
    # plural.
    crdOfKind ? {},
  }: let
    unitName = "${namePrefix}-${instanceName}-bootstrap-apply";
    repairName = "${namePrefix}-${instanceName}-bootstrap-repair";
    etcName = "clan-bootstrap/${instanceName}/bundle.yaml";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
    sleep = "${pkgs.coreutils}/bin/sleep";
    date = "${pkgs.coreutils}/bin/date";
    grep = "${pkgs.gnugrep}/bin/grep";
    apply = "${kubectl} apply --server-side --force-conflicts --field-manager=clan-bootstrap";
    selector = "clan.lol/cluster=${instanceName}";
    lease = writerLease instanceName;
    leaseSeconds = 3 * repairInterval;
    # jq: a document's API group ("" for the core group)
    groupOf = ''(.apiVersion | split("/") | if length == 1 then "" else .[0] end)'';
    # jq: a custom resource is a document of a non-builtin group (dotted,
    # not *.k8s.io); its CRD must be Established before it applies
    isNamedCr = ''(.kind | IN(${lib.concatMapStringsSep ", " builtins.toJSON (builtins.attrNames crdOfKind)}))'';
    isDottedCr = ''(${groupOf} | contains(".") and (endswith("k8s.io") | not))'';
    isCr =
      if crdOfKind == {}
      then isDottedCr
      else "(${isNamedCr} or ${isDottedCr})";
    # jq: group, kind, namespace and name of an object, joined by "|"
    # (never tabs: `read` collapses empty tab fields such as the core
    # group's "", and no Kubernetes name holds a "|")
    identity = ''[${groupOf}, .kind, (.metadata.namespace // ""), .metadata.name] | join("|")'';
    # The Lease, as bash functions: `acquire` returns 0 when this server
    # holds it (taken or renewed), 2 on a conflict, 1 on an error;
    # `release` gives it up when this server holds it.
    leaseFns = ''
      lease_get() {
        ${kubectl} get lease -n ${lease.namespace} ${lease.name} -o json > "$work/lease.json" 2> "$work/lease-errors"
      }
      acquire() {
        local attempt holder renew duration now expires
        for attempt in 1 2 3; do
          now=$(${date} -u +%Y-%m-%dT%H:%M:%S.%6NZ)
          if ! lease_get; then
            if ! ${grep} -e NotFound "$work/lease-errors" >/dev/null; then
              cat "$work/lease-errors" >&2
              return 1
            fi
            if ${jq} -n --arg me '${nodeName}' --arg now "$now" --argjson d ${toString leaseSeconds} \
              '{apiVersion: "coordination.k8s.io/v1", kind: "Lease", metadata: {name: "${lease.name}", namespace: "${lease.namespace}"}, spec: {holderIdentity: $me, leaseDurationSeconds: $d, acquireTime: $now, renewTime: $now, leaseTransitions: 0}}' \
              | ${kubectl} create -f - >/dev/null; then
              echo "${unitName}: took the writer Lease ${lease.namespace}/${lease.name}"
              return 0
            fi
            continue
          fi
          holder=$(${jq} -r '.spec.holderIdentity // ""' "$work/lease.json")
          renew=$(${jq} -r '.spec.renewTime // ""' "$work/lease.json")
          duration=$(${jq} -r '.spec.leaseDurationSeconds // 0' "$work/lease.json")
          expires=0
          if [ -n "$renew" ]; then
            expires=$(( $(${date} -d "$renew" +%s) + duration ))
          fi
          if [ "$holder" = '${nodeName}' ] || [ -z "$holder" ] || [ "$expires" -lt "$(${date} +%s)" ]; then
            # the resourceVersion in the object makes a race a conflict
            if ${jq} --arg me '${nodeName}' --arg now "$now" --argjson d ${toString leaseSeconds} \
              '(if .spec.holderIdentity == $me then . else .spec.acquireTime = $now | .spec.leaseTransitions = ((.spec.leaseTransitions // 0) + 1) end)
               | .spec.holderIdentity = $me | .spec.renewTime = $now | .spec.leaseDurationSeconds = $d' \
              "$work/lease.json" | ${kubectl} replace -f - >/dev/null; then
              if [ "$holder" != '${nodeName}' ]; then
                echo "${unitName}: took the writer Lease ${lease.namespace}/${lease.name} (held before by: ''${holder:-nobody})"
              fi
              return 0
            fi
            continue
          fi
          echo "${unitName}: WRITER CONFLICT: the writer Lease ${lease.namespace}/${lease.name} is held by $holder until $(${date} -u -d "@$expires" +%Y-%m-%dT%H:%M:%SZ); this server applies nothing. Moving clusterInit: deploy the old clusterInit server first (it releases the Lease)" >&2
          return 2
        done
        echo "${unitName}: cannot take the writer Lease (three conflicting updates)" >&2
        return 1
      }
      release() {
        if lease_get && [ "$(${jq} -r '.spec.holderIdentity // ""' "$work/lease.json")" = '${nodeName}' ]; then
          ${jq} '.spec.holderIdentity = null' "$work/lease.json" | ${kubectl} replace --request-timeout=10s -f - >/dev/null \
            && echo "${unitName}: released the writer Lease"
        fi
      }
    '';
    applyScript = name:
      pkgs.writeShellScript name ''
        set -euo pipefail
        export KUBECONFIG="${kubeconfigPath}"
        bundle=/etc/${etcName}
        work=$(${pkgs.coreutils}/bin/mktemp -d)
        trap '${pkgs.coreutils}/bin/rm -rf "$work"' EXIT
        # one apply at a time on this server (the deploy unit and the
        # repair timer)
        exec 9>/run/clan-writer-${instanceName}.lock
        ${pkgs.util-linux}/bin/flock 9
        ${leaseFns}
        # Wait for the LOCAL apiserver (the distro kubeconfig points at
        # loopback, not the per-node haproxy LB).
        i=0
        while [ "$i" -lt 120 ]; do
          if ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
            break
          fi
          i=$((i + 1))
          ${sleep} 5
        done
        ${kubectl} get --raw=/readyz >/dev/null

        status=0
        acquire || status=$?
        if [ "$status" -ne 0 ]; then
          exit 1
        fi

        ${pkgs.yq-go}/bin/yq eval-all -o=json '[.] | map(select(. != null))' "$bundle" > "$work/all.json"
        ${jq} '{apiVersion: "v1", kind: "List", items: [.[] | select(${isCr} | not)]}' "$work/all.json" > "$work/base.json"
        ${jq} '{apiVersion: "v1", kind: "List", items: [.[] | select(${isCr})]}' "$work/all.json" > "$work/crs.json"

        # 1. Everything but the custom resources (the guard copy too).
        ${apply} -f "$work/base.json" > "$work/applied"

        # 2. The Cilium operator creates its CRDs at runtime (the chart
        # ships no crds/ dir): wait until each CR's CRD is Established.
        crds=$(${jq} -r '[.items[]${lib.optionalString (crdOfKind != {}) " | select(${isNamedCr} | not)"} | ((.kind | ascii_downcase | if endswith("y") then .[:-1] + "ies" else . + "s" end) + "." + ${groupOf})] | unique | .[]' "$work/crs.json")
        deadline=$((SECONDS + 900))
        for crd in $crds${lib.concatMapStrings (crd: " ${crd}") (lib.unique (builtins.attrValues crdOfKind))}; do
          until ${kubectl} wait --for=condition=Established --timeout=10s "crd/$crd" >/dev/null 2>&1; do
            if [ "$SECONDS" -ge "$deadline" ]; then
              echo "${name}: CRD $crd is not Established after 15 minutes" >&2
              exit 1
            fi
            ${sleep} 5
          done
        done

        # 3. The custom resources.
        if [ "$(${jq} '.items | length' "$work/crs.json")" -gt 0 ]; then
          ${apply} -f "$work/crs.json" >> "$work/applied"
        fi
        # what changed (an unchanged object says "serverside-applied" too,
        # so the count is of every object; the log names the run)
        echo "${name}: applied $(${pkgs.coreutils}/bin/wc -l < "$work/applied") objects of the bundle"

        # 4. Prune (D40): delete what this unit applied before and the
        # bundle no longer has. Only objects labelled ${selector} that
        # carry a clan-bootstrap managed-fields entry; a document
        # without a namespace keeps its name in every namespace.
        ${jq} -r '.[] | ${identity}' "$work/all.json" | ${pkgs.coreutils}/bin/sort -u > "$work/keep"
        # an unavailable aggregated API makes discovery partial, not empty
        if ! ${kubectl} api-resources --verbs=list,delete -o name > "$work/resources"; then
          echo "${name}: API discovery is partial; pruning the listed resources only" >&2
        fi
        while read -r resource; do
          if ! ${kubectl} get "$resource" -A -l '${selector}' --show-managed-fields -o json > "$work/listed.json" 2>/dev/null; then
            echo "${name}: cannot list $resource; not pruned" >&2
            continue
          fi
          ${jq} -r --arg r "$resource" '.items[] | select(any(.metadata.managedFields[]?; .manager == "clan-bootstrap")) | (${identity}) + "|" + $r' "$work/listed.json"
        done < "$work/resources" | while IFS="|" read -r group kind ns name resource; do
          if ${grep} -Fxq "$group|$kind|$ns|$name" "$work/keep" \
            || ${grep} -Fxq "$group|$kind||$name" "$work/keep"; then
            continue
          fi
          echo "${name}: pruning $resource $ns/$name (no longer in the bundle)"
          if [ -n "$ns" ]; then
            ${kubectl} delete "$resource" -n "$ns" "$name" --ignore-not-found --wait=false
          else
            ${kubectl} delete "$resource" "$name" --ignore-not-found --wait=false
          fi
        done
      '';
  in {
    environment.etc.${etcName}.source = bundle;

    systemd.services."${unitName}" = {
      description = "Apply the ${instanceName} kubenix bootstrap bundle (SSA, idempotent, prunes its own objects)";
      # and the server's: its first start may come long after the boot (D231)
      wantedBy = ["multi-user.target" serverUnit];
      # After this node's own images are imported and tagged: the pods
      # of a new release do not start before its images are there
      # (R6-2). The unit exists on x86_64 with the default image set.
      after = [
        serverUnit
        "kube-cluster-${instanceName}-image-digest-aliases.service"
      ];
      requires = [serverUnit];
      # D40 (K4): a deploy that changes the deployed bundle re-runs the
      # apply; the server keeps running.
      restartTriggers = [config.environment.etc.${etcName}.source];
      # D40 (K5): bounded, growing retries (10 s up to 2 min, at most 12
      # starts an hour), then the unit stays failed and visible. The
      # repair timer keeps trying after that.
      unitConfig = {
        StartLimitIntervalSec = 3600;
        StartLimitBurst = 12;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
        RestartSteps = 5;
        RestartMaxDelaySec = 120;
        ExecStart = applyScript unitName;
        # The units leave this server (clusterInit moved away) or it
        # shuts down: give the Lease up, so the next writer need not
        # wait for it to expire. Never fails the stop.
        ExecStop = "-${pkgs.writeShellScript "${unitName}-release" ''
          set -u
          export KUBECONFIG="${kubeconfigPath}"
          work=$(${pkgs.coreutils}/bin/mktemp -d)
          trap '${pkgs.coreutils}/bin/rm -rf "$work"' EXIT
          ${leaseFns}
          release || true
        ''}";
      };
    };

    # The repair timer (R23): the same apply, every repairInterval.
    systemd.timers.${repairName} = {
      description = "Re-apply the ${instanceName} bundle: repair hand edits of Nix-owned objects (R23)";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "${toString (2 * repairInterval)}s";
        OnUnitInactiveSec = "${toString repairInterval}s";
        AccuracySec = "20s";
      };
    };
    systemd.services.${repairName} = {
      description = "Re-apply the ${instanceName} kubenix bootstrap bundle (SSA, force; drift repair, R23)";
      after = [
        serverUnit
        "${unitName}.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = applyScript repairName;
      };
    };
  };

  # DP-K10, DP-K11, DP-K13, DP-K30: the guards are kept and proven, on
  # EVERY server, on a timer (the clusterInit server included).
  #   restore   every guard object of the cluster's own copy (the
  #             ConfigMap the writer stored with the bundle) is applied
  #             again with server-side apply as `clan-bootstrap` (force):
  #             an absent guard is created, an edited one is put back
  #             (R20), and the writer's prune owns what was restored.
  #             Never from this server's own generation: the copy is the
  #             writer's. A copy that is gone fails the unit (limit L2).
  #   drift     Cilium's Nix-owned objects (R23, DP-K30): the safety keys
  #             of `cilium-config` and the BGP, LB-IPAM and pod pool
  #             objects are compared with the copy's, cluster against
  #             cluster (never this server's generation), only while every
  #             live object carries the copy's bundle id (else an apply is
  #             in progress), and reported (`CILIUM DRIFT`) only when two
  #             runs in a row see it. Only the writer repairs; a report
  #             touches no traffic.
  #   verify    behaviour, not presence: dry-run creates that each policy
  #             must refuse (a NodePort in `default` and in `kube-system`,
  #             a Cilium annotation on a pod, a hostPort in `kube-system`,
  #             on rke2 a HelmChart) and a LoadBalancer without ranges
  #             that the mutating policies must fix. A guard that does
  #             not hold, or a policy file missing on this node: the unit
  #             fails.
  #   re-judge  every existing Service is offered to admission again, all
  #             in one dry-run update. One that today's validating rules
  #             refuse, or whose fields a mutating policy would change
  #             (bundle.nix mutatedFields: the mutation would otherwise
  #             hide it), was admitted under older rules or while a guard
  #             was away: it is reported, never changed.
  mkGuardsKeeper = {
    pkgs,
    instanceName,
    namePrefix,
    serverUnit,
    kubeconfigPath,
    # bundle.nix guardCopy: { name; namespace; key; }
    guardCopy,
    # bundle.nix mutatedFields: the Service spec fields the mutating
    # policies own
    mutatedFields,
    # DP-K15: the cluster refuses `helm.cattle.io` objects (rke2)
    refuseHelmCharts ? false,
    # DP-K10: the node's policy files that must be there, by path
    guardFiles ? [],
    # B12: the admin kubeconfig; reported 30 days before it expires
    adminKubeconfig ? null,
    # B13: this server's node name; only the server that holds the
    # kube-controller-manager Lease re-judges the Services (one per tick)
    nodeName ? null,
  }: let
    guardsName = "${namePrefix}-${instanceName}-guards";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
    grep = "${pkgs.gnugrep}/bin/grep";
    sed = "${pkgs.gnused}/bin/sed";
    sleep = "${pkgs.coreutils}/bin/sleep";
    verifyName = "clan-guards-verify";
    meta = namespace: {
      name = verifyName;
      inherit namespace;
    };
    # Services no cluster admits: a NodePort answers every source (D78).
    # The policies are bound in every namespace, `kube-system` included.
    nodePort = namespace: {
      apiVersion = "v1";
      kind = "Service";
      metadata = meta namespace;
      spec = {
        type = "NodePort";
        selector.app = verifyName;
        ports = [{port = 65000;}];
      };
    };
    # A pod that passes Pod Security `restricted`, so the admission
    # policy (not Pod Security) is what refuses it.
    pod = namespace: extra: {
      apiVersion = "v1";
      kind = "Pod";
      metadata = meta namespace // (extra.metadata or {});
      spec = {
        securityContext = {
          runAsNonRoot = true;
          runAsUser = 65534;
          seccompProfile.type = "RuntimeDefault";
        };
        containers = [
          ({
              name = "verify";
              image = "registry.invalid/clan-guards-verify:0";
              securityContext = {
                allowPrivilegeEscalation = false;
                capabilities.drop = ["ALL"];
              };
            }
            // (extra.container or {}))
        ];
      };
    };
    # [{ what; policy; object; optional }]: each must be refused by the
    # named policy. `optional`: refused because the kind does not exist
    # is fine too (no helm CRD means no chart).
    refusals =
      [
        {
          what = "a NodePort Service in namespace default";
          policy = "clan-service-sources";
          object = nodePort "default";
        }
        {
          what = "a NodePort Service in namespace kube-system";
          policy = "clan-service-sources";
          object = nodePort "kube-system";
        }
        {
          what = "a pod with a Cilium annotation in namespace default";
          policy = "clan-cilium-annotations";
          object = pod "default" {metadata.annotations."policy.cilium.io/proxy-visibility" = "<Ingress/80/TCP/HTTP>";};
        }
        {
          # Pod Security exempts kube-system: only the policy stands
          what = "a pod with a hostPort in namespace kube-system";
          policy = "clan-host-ports-pods";
          object = pod "kube-system" {
            container.ports = [
              {
                containerPort = 65000;
                hostPort = 65000;
              }
            ];
          };
        }
      ]
      ++ lib.optional refuseHelmCharts {
        what = "a HelmChart in namespace default";
        policy = "clan-no-helm-charts";
        object = {
          apiVersion = "helm.cattle.io/v1";
          kind = "HelmChart";
          metadata = meta "default";
          spec.chart = verifyName;
        };
        optional = true;
      };
    # A LoadBalancer without ranges and with the traffic policy Cluster:
    # admitted, with the default ranges and Local (the mutating policies)
    unranged = pkgs.writeText "clan-guards-unranged-service.json" (builtins.toJSON {
      apiVersion = "v1";
      kind = "Service";
      metadata = meta "default";
      spec = {
        type = "LoadBalancer";
        externalTrafficPolicy = "Cluster";
        selector.app = verifyName;
        ports = [{port = 65000;}];
      };
    });
    fileOf = index: refusal: pkgs.writeText "clan-guards-refusal-${toString index}.json" (builtins.toJSON refusal.object);
    checks =
      lib.imap0 (index: refusal: ''
        if ! refused ${fileOf index refusal} '${refusal.policy}' ${
          if refusal.optional or false
          then "optional"
          else "required"
        }; then
          bad="$bad
          ${refusal.what} was admitted or refused by something else than ${refusal.policy}: $(printf '%s' "$out" | ${pkgs.coreutils}/bin/tr '\n' ' ')"
        fi
      '')
      refusals;
  in {
    systemd.timers.${guardsName} = {
      description = "Keep and prove the ${instanceName} guards (DP-K10)";
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitInactiveSec = "5min";
        AccuracySec = "20s";
      };
    };
    systemd.services.${guardsName} = {
      description = "Restore absent guards from the cluster's copy, prove the guards, re-judge Services (${instanceName})";
      after = [serverUnit];
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "clan-kube/${instanceName}";
        RuntimeDirectoryPreserve = true;
        ExecStart =
          (pkgs.writeShellScript guardsName ''
            set -uo pipefail
            export KUBECONFIG="${kubeconfigPath}"
            report=/run/clan-kube/${instanceName}/services-refused
            work=$(${pkgs.coreutils}/bin/mktemp -d)
            trap '${pkgs.coreutils}/bin/rm -rf "$work"' EXIT
            # a server that is down or still starting is not judged
            if ! ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
              echo "${guardsName}: the local API server does not answer; nothing done"
              exit 0
            fi
            failed=0

            # restore: apply the cluster's copy (R20): absent guards are
            # created, edited ones put back; each one changed is logged
            if ${kubectl} get configmap -n ${guardCopy.namespace} ${guardCopy.name} -o json > "$work/copy.json" 2> "$work/copy-errors"; then
              if ${jq} -e --arg key '${guardCopy.key}' '.data[$key] | fromjson | select(.kind == "List")' "$work/copy.json" > "$work/guards.json" 2>/dev/null; then
                # with the managed fields: who set what (below)
                ${kubectl} get -f "$work/guards.json" --ignore-not-found --show-managed-fields -o json > "$work/before.json" 2>/dev/null || true
                : > "$work/errors"
                # a server-side apply never drops what another manager
                # set (a set list keeps its items: Warn beside Deny), so
                # a guard whose spec another manager touched is first
                # replaced whole by the copy
                ${jq} -c --slurpfile before "$work/before.json" '
                  def items($l): ($l[0] // {}) | if .kind == "List" then .items else [.] end | map(select(.metadata != null));
                  [items($before)[]
                    | select(any(.metadata.managedFields[]?; .manager != "clan-bootstrap" and ((.fieldsV1 // {}) | has("f:spec") or has("f:specs"))))
                    | .kind + "/" + .metadata.name] as $foreign
                  | .items[] | select((.kind + "/" + .metadata.name) | IN($foreign[]))
                ' "$work/guards.json" > "$work/foreign" 2>/dev/null || true
                while read -r object; do
                  printf '%s' "$object" | ${kubectl} replace --field-manager=clan-bootstrap -f - > /dev/null 2>> "$work/errors" || true
                done < "$work/foreign"
                ${kubectl} apply --server-side --force-conflicts --field-manager=clan-bootstrap -f "$work/guards.json" > /dev/null 2>> "$work/errors" || true
                ${kubectl} get -f "$work/guards.json" --ignore-not-found -o json > "$work/after.json" 2>/dev/null || true
                # an object whose generation moved, or that was absent,
                # was changed by this apply: absent or edited (a status
                # write, such as the API server's type check of a policy,
                # moves the resourceVersion, never the generation)
                ${jq} -r -n --slurpfile before "$work/before.json" --slurpfile after "$work/after.json" '
                  def items($l): ($l[0] // {}) | if .kind == "List" then .items else [.] end | map(select(.metadata != null));
                  (items($before) | map({key: (.kind + "/" + .metadata.name), value: .metadata.generation}) | from_entries) as $was
                  | items($after)[]
                  | (.kind + "/" + .metadata.name) as $id
                  | if $was | has($id) | not then "\($id) (absent)" elif $was[$id] != .metadata.generation then "\($id) (edited)" else empty end
                ' > "$work/restored" 2>/dev/null || true
                if [ -s "$work/restored" ]; then
                  ${sed} 's/^/${guardsName}: GUARD RESTORED from the guard copy: /' "$work/restored"
                fi
                # a guard policy whose CRD is not there yet is the
                # writer's to wait for; every other error is one; a
                # deprecation warning is no error
                if ${grep} -v -e '^Warning: ' -e 'no matches for kind' -e 'ensure CRDs are installed' "$work/errors" | ${grep} . > "$work/real"; then
                  ${sed} 's/^/${guardsName}: restore: /' "$work/real" >&2
                  failed=1
                fi
              else
                echo "${guardsName}: GUARD COPY BROKEN: configmap ${guardCopy.namespace}/${guardCopy.name} holds no object list under ${guardCopy.key}; the clusterInit server writes it again at its next bundle apply" >&2
                failed=1
              fi
            elif ${grep} -e NotFound "$work/copy-errors" >/dev/null; then
              echo "${guardsName}: GUARD COPY MISSING: configmap ${guardCopy.namespace}/${guardCopy.name} is not in the cluster, so no guard can be restored. The clusterInit server writes it with the bundle: deploy it or restart its bootstrap-apply unit" >&2
              failed=1
            else
              ${sed} 's/^/${guardsName}: cannot read the guard copy: /' "$work/copy-errors" >&2
              failed=1
            fi

            # drift (R23, DP-K30): Cilium's Nix-owned objects against the
            # copy, cluster against cluster
            drift=/run/clan-kube/${instanceName}/cilium-drift
            if [ -s "$work/copy.json" ] && ${jq} -e --arg key '${guardCopy.ciliumKey}' '.data[$key] | fromjson' "$work/copy.json" > "$work/cilium-copy.json" 2>/dev/null; then
              ${kubectl} get configmap -n kube-system cilium-config -o json > "$work/live-config.json" 2>/dev/null || echo '{}' > "$work/live-config.json"
              targets=$(${jq} -r '.objects[] | "\(.resource)/\(.name)"' "$work/cilium-copy.json")
              echo '{"kind": "List", "items": []}' > "$work/live-objects.json"
              if [ -n "$targets" ]; then
                # shellcheck disable=SC2086
                ${kubectl} get $targets --ignore-not-found -o json > "$work/live-objects.json" 2>/dev/null || true
              fi
              ${jq} -r -n \
                --slurpfile copy "$work/cilium-copy.json" \
                --slurpfile config "$work/live-config.json" \
                --slurpfile objects "$work/live-objects.json" '
                # $a holds what the copy says; the API server may add
                # defaults to $b, so $a must be contained in $b
                def sub($a; $b):
                  if ($a | type) == "object" then (($b | type) == "object") and ([$a | keys[] as $k | sub($a[$k]; $b[$k])] | all)
                  elif ($a | type) == "array" then (($b | type) == "array") and (($a | length) == ($b | length)) and ([range($a | length) as $i | sub($a[$i]; $b[$i])] | all)
                  else $a == $b end;
                $copy[0] as $c
                | ($objects[0] | if .kind == "List" then .items else [.] end) as $live
                | ([$config[0]] + $live | map(.metadata.labels["clan.lol/config-hash"] // "") | unique) as $ids
                | if ($ids | any(. != $c.configHash)) then "PENDING"
                  else
                    ($c.config.data | to_entries[] | select($config[0].data[.key] != .value)
                      | "ConfigMap/cilium-config \(.key) is \($config[0].data[.key] | tojson), the copy says \(.value | tojson)"),
                    ($c.objects[] | . as $o
                      | ($live | map(select(.kind == $o.kind and .metadata.name == $o.name)) | first) as $l
                      | if $l == null then "\($o.kind)/\($o.name) is absent"
                        elif sub($o.spec; $l.spec) | not then "\($o.kind)/\($o.name): its spec differs from the copy"
                        else empty end)
                  end
              ' > "$work/drift" 2> "$work/drift-errors" || {
                ${sed} 's/^/${guardsName}: drift: /' "$work/drift-errors" >&2
                failed=1
              }
              if ${grep} -Fx PENDING "$work/drift" >/dev/null; then
                echo "${guardsName}: Cilium objects of two bundles (an apply in progress): drift not judged"
                ${pkgs.coreutils}/bin/rm -f "$drift"
              else
                ${pkgs.coreutils}/bin/sort -u "$work/drift" > "$work/drift-now"
                # counted only when two runs in a row see it
                if [ -f "$drift" ]; then
                  ${pkgs.coreutils}/bin/comm -12 "$drift" "$work/drift-now" > "$work/drift-both"
                  if [ -s "$work/drift-both" ]; then
                    ${sed} 's/^/${guardsName}: CILIUM DRIFT (the clusterInit server repairs it at its next apply): /' "$work/drift-both" >&2
                    failed=1
                  fi
                fi
                ${pkgs.coreutils}/bin/mv "$work/drift-now" "$drift"
              fi
            fi

            # B12: the shared admin certificate, 30 days ahead
            ${lib.optionalString (adminKubeconfig != null) ''
              if [ -r ${adminKubeconfig} ]; then
                if ! ${grep} client-certificate-data ${adminKubeconfig} | ${pkgs.gawk}/bin/awk '{print $2}' | ${pkgs.coreutils}/bin/base64 -d \
                  | ${pkgs.openssl}/bin/openssl x509 -noout -checkend 2592000 >/dev/null 2>&1; then
                  echo "${guardsName}: ADMIN CERTIFICATE EXPIRES within 30 days (or is unreadable): run clan vars generate --regenerate --generator kube-admin-kubeconfig-${instanceName}, then deploy the servers" >&2
                  failed=1
                fi
              fi
            ''}

            # verify: the node's policy files
            ${lib.concatMapStrings (file: ''
                if [ ! -s ${file} ]; then
                  echo "${guardsName}: GUARD MISSING: the policy file ${file} is not on this node" >&2
                  failed=1
                fi
              '')
              guardFiles}

            # verify: behaviour. $1 the object, $2 the policy that must
            # refuse it, $3 "optional" when an unknown kind is fine.
            refused() {
              if out=$(${kubectl} create --dry-run=server -f "$1" 2>&1); then
                return 1
              fi
              if printf '%s' "$out" | ${grep} -e "ValidatingAdmissionPolicy '$2'" >/dev/null; then
                return 0
              fi
              [ "$3" = optional ] && printf '%s' "$out" | ${grep} -e 'no matches for kind' >/dev/null
            }
            # a policy that was just put back needs a few seconds to act
            # (2.5 s in the probes): the proof is tried for 20 s
            tries=0
            while :; do
              bad=""
              ${lib.concatStrings checks}
              if fixed=$(${kubectl} create --dry-run=server -o json -f ${unranged} 2>&1) \
                && printf '%s' "$fixed" | ${jq} -e '.spec.externalTrafficPolicy == "Local" and ((.spec.loadBalancerSourceRanges // []) | length > 0)' >/dev/null 2>&1; then
                :
              else
                bad="$bad
              a LoadBalancer Service without ranges was not given the default ranges and the traffic policy Local: $(printf '%s' "$fixed" | ${pkgs.coreutils}/bin/tr '\n' ' ')"
              fi
              if [ -z "$bad" ]; then
                break
              fi
              tries=$((tries + 1))
              if [ "$tries" -ge 10 ]; then
                printf '%s\n' "$bad" | ${grep} . | ${sed} 's/^ */${guardsName}: GUARD DOES NOT HOLD: /' >&2
                failed=1
                break
              fi
              ${sleep} 2
            done

            # re-judge every Service under today's rules, in one dry-run,
            # on one server per tick (B13): the holder of the
            # kube-controller-manager Lease (its identity is
            # "<node>_<id>"); the others keep the last report as it is
            : > "$work/refused"
            rejudge=1
            ${lib.optionalString (nodeName != null) ''
              holder=$(${kubectl} get lease -n kube-system kube-controller-manager -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
              case "$holder" in
                ${nodeName}_* | ${nodeName}) ;;
                "") ;;
                *) rejudge=0 ;;
              esac
            ''}
            if [ "$rejudge" = 0 ]; then
              :
            elif ${kubectl} get services -A -o json > "$work/services.json"; then
              ${jq} '{apiVersion: "v1", kind: "List", items: [.items[] | del(.status, .metadata.managedFields, .metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp)]}' "$work/services.json" > "$work/each.json"
              if [ "$(${jq} '.items | length' "$work/each.json")" -gt 0 ]; then
                ${kubectl} replace --dry-run=server -o json -f "$work/each.json" > "$work/judged.json" 2> "$work/judge-errors" || true
                # refused: absent from the output, with an admission
                # policy's refusal naming it; changed: a field a mutating
                # policy owns differs (today's rules would not admit the
                # Service as it is stored)
                ${jq} -r -n \
                  --slurpfile services "$work/each.json" \
                  --slurpfile judged "$work/judged.json" \
                  --rawfile errors "$work/judge-errors" \
                  --argjson fields '${builtins.toJSON mutatedFields}' '
                  ($judged | map(if .kind == "List" then .items[] else . end) | map({key: (.metadata.namespace + "/" + .metadata.name), value: .}) | from_entries) as $out
                  | ($errors | split("\n")) as $lines
                  | $services[0].items[]
                  | . as $s
                  | ($s.metadata.namespace + "/" + $s.metadata.name) as $id
                  | if $out[$id] == null then
                      ($lines | map(select(contains("services \"" + $s.metadata.name + "\"") and contains("ValidatingAdmissionPolicy")))) as $why
                      | if ($why | length) > 0 then "\($id): \($why | join(" "))" else empty end
                    else
                      $out[$id] as $j
                      | [$fields[] | select($s.spec[.] != $j.spec[.])] as $changed
                      | if ($changed | length) > 0 then "\($id): a mutating admission policy would change \($changed | map("spec.\(.) to \($j.spec[.] | tojson)") | join(", ")); as stored, today'"'"'s rules do not admit it" else empty end
                    end
                ' > "$work/refused" 2> "$work/judge-jq" || {
                  ${sed} 's/^/${guardsName}: re-judge: /' "$work/judge-jq" >&2
                  failed=1
                }
              fi
            fi
            if [ "$rejudge" = 1 ]; then
              ${pkgs.coreutils}/bin/mv "$work/refused" "$report"
            fi
            if [ -s "$report" ] && [ "$rejudge" = 1 ]; then
              ${sed} 's/^/${guardsName}: SERVICE REFUSED BY TODAY'"'"'S RULES (admitted earlier; not changed): /' "$report" >&2
            fi
            exit "$failed"
          '').overrideAttrs
          (_: {
            # the verify set, for eval tests (the script text is not
            # eval-inspectable)
            passthru.refusals = map (refusal: {inherit (refusal) what policy;}) refusals;
          });
      };
    };
  };

  # The Hubble TLS secrets (D96), from clan vars on the clusterInit node:
  #   hubble-server-certs        every agent's server certificate (SAN
  #                              `*.<cluster>.hubble-grpc.cilium.io`) and
  #                              the group CA its clients must chain to
  #   hubble-relay-client-certs  Relay's client certificate and the group
  #                              CA it verifies every agent of the group by
  #   hubble-relay-server-certs  Relay's server certificate (R5: Relay
  #                              serves mutual TLS; its clients must hold
  #                              a certificate of the group CA)
  #   hubble-ui-client-certs     the UI's client certificate to Relay
  # The unit runs BEFORE the bundle apply, so the agents and Relay start
  # with their certificates mounted. A later change needs no rollout: the
  # kubelet updates the mounted Secret and Hubble reloads its files.
  # Key material never enters the bundle or the Nix store.
  mkHubbleSecretsApply = {
    pkgs,
    instanceName,
    namePrefix,
    bootstrapUnit,
    serverUnit,
    kubeconfigPath,
    # the kube-hubble-<instance> generator's files attrset
    files,
  }: let
    unitName = "${namePrefix}-${instanceName}-hubble-secrets";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
    # K8: jq reads the files itself, so no key reaches a command line
    secret = name: cert: ''
      test -s ${files."ca.crt".path}
      test -s ${files."${cert}.crt".path}
      test -s ${files."${cert}.key".path}
      ${jq} -n \
        --arg name "${name}" \
        --rawfile ca ${files."ca.crt".path} \
        --rawfile crt ${files."${cert}.crt".path} \
        --rawfile key ${files."${cert}.key".path} \
        '{apiVersion:"v1",kind:"Secret",metadata:{name:$name,namespace:"kube-system"},type:"kubernetes.io/tls",data:{"ca.crt":($ca|@base64),"tls.crt":($crt|@base64),"tls.key":($key|@base64)}}'
    '';
  in {
    clan.core.vars.generators."kube-hubble-${instanceName}".files = lib.genAttrs ["server.key" "relay.key" "relay-server.key" "ui.key"] (_: {
      restartUnits = ["${unitName}.service"];
    });

    systemd.services."${unitName}" = {
      description = "Apply the ${instanceName} Hubble TLS secrets (clan vars material, idempotent)";
      wantedBy = ["multi-user.target" serverUnit];
      after = [serverUnit];
      before = [bootstrapUnit];
      requires = [serverUnit];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
        ExecStart = pkgs.writeShellScript unitName ''
          set -euo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          i=0
          while [ "$i" -lt 120 ]; do
            if ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
              break
            fi
            i=$((i + 1))
            ${pkgs.coreutils}/bin/sleep 5
          done
          ${kubectl} get --raw=/readyz >/dev/null
          {
            ${secret "hubble-server-certs" "server"}
            ${secret "hubble-relay-client-certs" "relay"}
            ${secret "hubble-relay-server-certs" "relay-server"}
            ${secret "hubble-ui-client-certs" "ui"}
          } | ${jq} -s '{apiVersion:"v1",kind:"List",items:.}' \
            | ${kubectl} apply --server-side --field-manager=clan-hubble -f -
        '';
      };
    };
  };

  # The TopoLVM pod webhook's serving certificate (specs/topolvm.md §4.2,
  # D167, D171), from clan vars on the clusterInit node, as the Hubble
  # certificates above: a Secret of type kubernetes.io/tls in TopoLVM's
  # namespace, written before the bundle creates the controller that
  # mounts it. The unit creates the namespace when it is not there yet
  # (the bundle sets its labels). The key never enters the bundle or the
  # Nix store. No cert-manager.
  mkTopolvmSecretsApply = {
    pkgs,
    instanceName,
    namePrefix,
    bootstrapUnit,
    serverUnit,
    kubeconfigPath,
    namespace,
    secretName,
    # the kube-topolvm-webhook-<instance> generator's files attrset
    files,
  }: let
    unitName = "${namePrefix}-${instanceName}-topolvm-secrets";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
  in {
    clan.core.vars.generators."kube-topolvm-webhook-${instanceName}".files."tls.key".restartUnits = ["${unitName}.service"];

    systemd.services."${unitName}" = {
      description = "Apply the ${instanceName} TopoLVM webhook certificate (clan vars material, idempotent)";
      wantedBy = ["multi-user.target" serverUnit];
      after = [serverUnit];
      before = [bootstrapUnit];
      requires = [serverUnit];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
        ExecStart = pkgs.writeShellScript unitName ''
          set -euo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          i=0
          while [ "$i" -lt 120 ]; do
            if ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
              break
            fi
            i=$((i + 1))
            ${pkgs.coreutils}/bin/sleep 5
          done
          ${kubectl} get --raw=/readyz >/dev/null
          test -s ${files."tls.crt".path}
          test -s ${files."tls.key".path}
          # K8: jq reads the files itself, so no key reaches a command line
          ${jq} -n \
            --rawfile crt ${files."tls.crt".path} \
            --rawfile key ${files."tls.key".path} \
            '{apiVersion:"v1",kind:"List",items:[
              {apiVersion:"v1",kind:"Namespace",metadata:{name:"${namespace}"}},
              {apiVersion:"v1",kind:"Secret",metadata:{name:"${secretName}",namespace:"${namespace}"},type:"kubernetes.io/tls",data:{"tls.crt":($crt|@base64),"tls.key":($key|@base64)}}
            ]}' \
            | ${kubectl} apply --server-side --field-manager=clan-topolvm -f -
        '';
      };
    };
  };

  # DP-F22: a node shutdown leaves no clutter. The kubelet's graceful
  # shutdown refuses new pods (reason `NodeShutdown`) and stops running
  # ones (`Terminated`); each stays a Failed pod, and Kubernetes' pod
  # garbage collector removes them only above 12500. Every server runs
  # this every 5 minutes; the kube-controller-manager Lease holder
  # deletes such pods when a controller owns them (it made a new one
  # already); a bare pod's record stays, it may be all that is left of it.
  mkShutdownLeftovers = {
    pkgs,
    instanceName,
    namePrefix,
    serverUnit,
    kubeconfigPath,
    nodeName,
  }: let
    unitName = "${namePrefix}-${instanceName}-shutdown-leftovers";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
  in {
    systemd.timers."${unitName}" = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitInactiveSec = "5min";
        AccuracySec = "20s";
      };
    };
    systemd.services."${unitName}" = {
      description = "Delete the Failed pods a node shutdown left (${instanceName}, DP-F22)";
      after = [serverUnit];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "5min";
        ExecStart = pkgs.writeShellScript unitName ''
          set -uo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          k="${kubectl} --request-timeout=20s"
          $k get --raw=/readyz >/dev/null 2>&1 || { echo "${unitName}: the local API server does not answer; nothing done"; exit 0; }
          holder=$($k get lease -n kube-system kube-controller-manager -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
          case "$holder" in
            ${nodeName}_* | ${nodeName}) ;;
            *) exit 0 ;;
          esac
          pods=$($k get pods -A --field-selector=status.phase=Failed -o json 2>/dev/null \
            | ${jq} -r '.items[]
                | select(.status.reason == "NodeShutdown" or .status.reason == "Terminated")
                | select(any(.metadata.ownerReferences[]?; .controller == true))
                | "\(.metadata.namespace) \(.metadata.name)"') || { echo "${unitName}: could not list the pods; nothing done"; exit 0; }
          [ -n "$pods" ] || exit 0
          count=0
          while read -r namespace name; do
            $k delete pod -n "$namespace" "$name" --wait=false >/dev/null 2>&1 && count=$((count + 1))
          done <<< "$pods"
          echo "${unitName}: SHUTDOWN LEFTOVERS DELETED: $count Failed pods a node shutdown left"
        '';
      };
    };
  };

  # D96: Relay knows the mesh's nodes. Relay learns nodes from the
  # agent's peer service, which Cilium's node manager tells of a new node
  # only when the node's ipcache update wins; a node replayed to a new
  # subscriber always counts. Relay starts before the mesh is up, so it
  # was never told of a peer's nodes (`<distro>-clustermesh-selective`
  # CM06, VM runs 2026-12-08/09; a restart fixed it every time). Each
  # server compares, every 5 minutes, the nodes its agent holds with the
  # nodes Relay lists; the server that holds the kube-controller-manager
  # Lease restarts Relay when nodes are missing (once its pod is older
  # than 2 minutes: time to connect).
  mkHubblePeers = {
    pkgs,
    instanceName,
    namePrefix,
    serverUnit,
    kubeconfigPath,
    nodeName,
  }: let
    unitName = "${namePrefix}-${instanceName}-hubble-peers";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
  in {
    systemd.timers."${unitName}" = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitInactiveSec = "5min";
        AccuracySec = "20s";
      };
    };
    systemd.services."${unitName}" = {
      description = "Restart Hubble Relay when it lacks a node the agent knows (${instanceName}, D96)";
      after = [serverUnit];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "5min";
        ExecStart = pkgs.writeShellScript unitName ''
          set -uo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          k="${kubectl} --request-timeout=20s"
          work=$(${pkgs.coreutils}/bin/mktemp -d)
          trap '${pkgs.coreutils}/bin/rm -rf "$work"' EXIT
          $k get --raw=/readyz >/dev/null 2>&1 || { echo "${unitName}: the local API server does not answer; nothing done"; exit 0; }
          holder=$($k get lease -n kube-system kube-controller-manager -o jsonpath='{.spec.holderIdentity}' 2>/dev/null || true)
          case "$holder" in
            ${nodeName}_* | ${nodeName}) ;;
            *) exit 0 ;;
          esac
          agent=$($k -n kube-system get pod -l k8s-app=cilium --field-selector spec.nodeName=${nodeName} -o name 2>/dev/null | ${pkgs.coreutils}/bin/head -n1)
          relay=$($k -n kube-system get svc hubble-relay -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
          [ -n "$agent" ] && [ -n "$relay" ] || { echo "${unitName}: no agent or no Relay yet; nothing done"; exit 0; }
          ${pkgs.coreutils}/bin/timeout 60 $k -n kube-system exec "$agent" -c cilium-agent -- cilium-dbg node list -o json > "$work/nodes.json" 2>/dev/null || { echo "${unitName}: the agent did not list its nodes; nothing done"; exit 0; }
          # `name` is `<cluster>/<node>` already (Cilium's full name)
          ${jq} -r '.[] | if (.name | contains("/")) then .name else "\(.cluster // "default")/\(.name)" end' "$work/nodes.json" | ${pkgs.coreutils}/bin/sort -u > "$work/known"
          ${pkgs.coreutils}/bin/timeout 60 $k -n kube-system exec "$agent" -c cilium-agent -- hubble list nodes --server "$relay:443" --tls --tls-server-name ui.hubble-relay.cilium.io \
            --tls-ca-cert-files /var/lib/cilium/tls/hubble/client-ca.crt --tls-client-cert-file /var/lib/cilium/tls/hubble/server.crt --tls-client-key-file /var/lib/cilium/tls/hubble/server.key \
            > "$work/listed.txt" 2>/dev/null || { echo "${unitName}: Relay did not answer; nothing done"; exit 0; }
          # every node Relay was told of, whatever its state: a node that
          # is down is Relay's to show, not a reason to restart it
          ${pkgs.gawk}/bin/awk 'NR > 1 {print $1}' "$work/listed.txt" | ${pkgs.coreutils}/bin/sort -u > "$work/listed"
          missing=$(${pkgs.coreutils}/bin/comm -23 "$work/known" "$work/listed" | ${pkgs.coreutils}/bin/tr '\n' ' ')
          [ -n "$missing" ] || exit 0
          started=$($k -n kube-system get pod -l k8s-app=hubble-relay -o jsonpath='{.items[0].status.startTime}' 2>/dev/null || true)
          if [ -n "$started" ] && [ $(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/date -d "$started" +%s) )) -lt 120 ]; then
            echo "${unitName}: Relay lacks $missing but started less than 2 minutes ago; asked again next time"
            exit 0
          fi
          echo "${unitName}: HUBBLE RELAY RESTARTED: it lacked $missing"
          $k -n kube-system rollout restart deployment/hubble-relay
        '';
      };
    };
  };

  # The ClusterMesh apiserver TLS secrets (D60): this oneshot supplies the
  # clan vars material on the clusterInit node (the shared mesh group CA +
  # the per-cluster leaf set; SANs carry the cluster's published endpoints).
  # Key material never enters the bundle/Nix store: the unit reads the
  # deployed vars files and base64-encodes them at runtime.
  #
  # The four secrets are exactly what the upstream Deployment mounts:
  #   clustermesh-apiserver-server-cert  (etcd server + apiserver serverAuth)
  #   clustermesh-apiserver-admin-cert   (etcd admin client, root role)
  #   clustermesh-apiserver-remote-cert  (projected as common-etcd-client —
  #                                      what PEERS dial with, CN remote-<cluster>)
  #   clustermesh-apiserver-local-cert   (local agents/kvstoremesh reader)
  mkClustermeshSecretsApply = {
    pkgs,
    instanceName,
    namePrefix,
    # unit ordering after the bootstrap-apply unit (same name the distro
    # passes to mkBootstrapApply): the bundle creates the apiserver
    # objects; the secrets must follow so the pods mount real material.
    bootstrapUnit,
    serverUnit,
    kubeconfigPath,
    # the kube-clustermesh-<instance> generator's files attrset
    files,
  }: let
    unitName = "${namePrefix}-${instanceName}-clustermesh-secrets";
    kubectl = "${pkgs.kubectl}/bin/kubectl";
    jq = "${pkgs.jq}/bin/jq";
    leaves = [
      "server"
      "admin"
      "remote"
      "local"
    ];
    # K8: jq reads the files itself (--rawfile) and encodes them, so no
    # key material ever reaches a command line (/proc/<pid>/cmdline is
    # world-readable).
    secret = name: cert: ''
      test -s ${files."ca.crt".path}
      test -s ${files."${cert}.crt".path}
      test -s ${files."${cert}.key".path}
      ${jq} -n \
        --arg name "${name}" \
        --rawfile ca ${files."ca.crt".path} \
        --rawfile crt ${files."${cert}.crt".path} \
        --rawfile key ${files."${cert}.key".path} \
        '{apiVersion:"v1",kind:"Secret",metadata:{name:$name,namespace:"kube-system"},type:"kubernetes.io/tls",data:{"ca.crt":($ca|@base64),"tls.crt":($crt|@base64),"tls.key":($key|@base64)}}'
    '';
  in {
    # D40 (K4): a regenerated leaf key re-runs this unit on deploy (the
    # public certificates are store paths in the script, so a new one
    # changes the unit itself). Set here, on the clusterInit node that
    # has the unit, not in the shared generator.
    clan.core.vars.generators."kube-clustermesh-${instanceName}".files = lib.genAttrs (map (l: "${l}.key") leaves) (_: {
      restartUnits = ["${unitName}.service"];
    });

    systemd.services."${unitName}" = {
      description = "Apply the ${instanceName} ClusterMesh apiserver TLS secrets (clan vars material, idempotent)";
      wantedBy = ["multi-user.target" serverUnit];
      after = [
        serverUnit
        bootstrapUnit
      ];
      requires = [serverUnit];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
        ExecStart = pkgs.writeShellScript unitName ''
          set -euo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          i=0
          while [ "$i" -lt 120 ]; do
            if ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
              break
            fi
            i=$((i + 1))
            ${pkgs.coreutils}/bin/sleep 5
          done
          ${kubectl} get --raw=/readyz >/dev/null
          {
            ${secret "clustermesh-apiserver-server-cert" "server"}
            ${secret "clustermesh-apiserver-admin-cert" "admin"}
            ${secret "clustermesh-apiserver-remote-cert" "remote"}
            ${secret "clustermesh-apiserver-local-cert" "local"}
          } | ${jq} -s '{apiVersion:"v1",kind:"List",items:.}' \
            | ${kubectl} apply --server-side --field-manager=clan-clustermesh -f -
          # The chart-generated Secret objects are absent from the bundle,
          # so apiserver pods start only after this unit supplies their
          # mounts. The pods must run the vars-issued certificates, so the
          # pod template carries the digest of the public certificates:
          # a new set changes the template, which rolls the pods. Only a
          # change rolls (a rollout drops every mesh peer's session,
          # specs/gateway.md §16.3), and a run that died after the apply
          # still rolls next time, because the digest is the state (K8).
          digest=$(${pkgs.coreutils}/bin/cat ${
            lib.concatMapStringsSep " " (l: files."${l}.crt".path) leaves
          } ${files."ca.crt".path} | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -c1-32)
          current=$(${kubectl} get deployment/clustermesh-apiserver -n kube-system \
            -o jsonpath='{.spec.template.metadata.annotations.clan\.lol/mesh-secrets}')
          if [ "$current" != "$digest" ]; then
            ${kubectl} patch deployment/clustermesh-apiserver -n kube-system --type=merge \
              -p "{\"spec\":{\"template\":{\"metadata\":{\"annotations\":{\"clan.lol/mesh-secrets\":\"$digest\"}}}}}"
          else
            echo "${unitName}: the ClusterMesh certificates are unchanged; no rollout"
          fi
          # Not waited for (D292): its replicas each want a server of their
          # own, so on the first server of a new cluster the rollout ends
          # only when the others have joined, and boot and `deploy switch`
          # would wait for machines that come after this one.
        '';
      };
    };
  };
}
