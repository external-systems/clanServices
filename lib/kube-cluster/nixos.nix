# NixOS fragment builders — the systemd pieces of the pre-generated PKI
# design. Distro-parameterized: rke2 syncs into
# /var/lib/rancher/rke2/server/tls before rke2-server.service; k3s has its
# own tls dir and unit name. Returns plain attrsets for the caller to
# mkMerge into its node config.
#
# The PKI sync installs the kube-pki-<instance> var files (deployed by
# the clan vars machinery) into the distro's tls dir BEFORE the server
# starts: rke2/k3s then adopt the pre-generated CAs instead of generating
# their own (the "custom CA" flow), keeping every server on one CA tree
# and making the admin kubeconfig / haproxy healthcheck certs verifiable
# cluster-wide. A later, different CA set is staged, never copied into a
# live TLS dir (K10: rke2 then refuses to start; rotation is
# `rke2 certificate rotate-ca`).
{lib, ...}: {
  # Kube drain (plan slice 7, probe Z of 2026-11-30): a planned reboot
  # or shutdown moves the pods away first.
  #   every node   the kubelet's own graceful node shutdown, from a
  #                drop-in of its configuration directory: pods get their
  #                termination grace, the node refuses new pods. And a
  #                delay inhibitor that waits for logind's
  #                PrepareForShutdown, then cordons the node. The cordon
  #                leaves a marker; the next boot uncordons only then, so
  #                a cordon by hand stays.
  #   a server     cordons with the admin kubeconfig and drains the node
  #                too (60 s at most, so a blocking PodDisruptionBudget
  #                cannot hold a shutdown for ever).
  #   an agent     cordons with the kubelet's own credential (the Node
  #                authorizer lets a node patch its own Node object;
  #                NodeRestriction refuses taint changes, not
  #                `unschedulable`); the kubelet's graceful shutdown
  #                stops its pods. Without the cordon a shutting-down
  #                agent stayed schedulable for the pods that tolerate
  #                `not-ready` (Cilium's operator, which must, for the
  #                bootstrap): the kubelet refused each one and about 78
  #                Failed pods stayed behind per reboot (rke2-join,
  #                VM runs 2026-12-09).
  # A restart of FRR alone moves traffic by `fabric-drain` and touches
  # none of this.
  mkDrain = {
    pkgs,
    namePrefix,
    nodeName,
    dataDir,
    kubeconfigPath,
    runtimeUnit,
    isServer,
    # an elastic worker leaves for good: it moves its pods away itself, for
    # this many seconds at most. Null: the kubelet's shutdown stops them
    evictFor ? null,
  }: let
    state = "/var/lib/clan-kube-drain";
    # With the kubelet's identity, which may evict its own node's pods and
    # nothing else. An eviction a PodDisruptionBudget refuses is asked again.
    evict = ''
      own_pods() {
        kubectl get pods -A --field-selector "spec.nodeName=$node" -o json | jq -r '.items[]
          | select(.metadata.annotations["kubernetes.io/config.mirror"] == null)
          | select(any(.metadata.ownerReferences[]?; .kind == "DaemonSet") | not)
          | select(.status.phase != "Succeeded" and .status.phase != "Failed")
          | "\(.metadata.namespace) \(.metadata.name)"'
      }
      end=$((SECONDS + ${toString evictFor}))
      while left=$(own_pods) || left=unknown; [ -n "$left" ]; do
        if [ "$SECONDS" -ge "$end" ]; then
          echo "pods are left after ${toString evictFor} s: the shutdown goes on" >&2
          break
        fi
        if [ "$left" != unknown ]; then
          while read -r namespace pod; do
            jq -n --arg namespace "$namespace" --arg name "$pod" \
              '{apiVersion: "policy/v1", kind: "Eviction", metadata: {$name, $namespace}}' \
              | kubectl create --raw "/api/v1/namespaces/$namespace/pods/$pod/eviction" -f - >/dev/null 2>&1 || true
          done <<< "$left"
        fi
        sleep 2
      done
      [ -n "$left" ] || echo "drained in $((SECONDS - end + ${toString evictFor})) s"
      # D289: what is left (the DaemonSets) stops here, not by the kubelet.
      # The entries have to have heard first (D288), and a kubelet that
      # runs would start it again.
      [ "$SECONDS" -ge 5 ] || sleep $((5 - SECONDS))
      systemctl stop ${runtimeUnit} || true
      systemctl kill --signal=TERM 'cri-containerd-*.scope' || true
      for _ in $(seq 30); do
        [ -n "$(systemctl list-units --state=active --plain --no-legend 'cri-containerd-*.scope')" ] || break
        sleep 1
      done
      systemctl kill --signal=KILL 'cri-containerd-*.scope' 2>/dev/null || true
      echo "the containers are stopped"
    '';
    shutdownConf = builtins.toJSON {
      apiVersion = "kubelet.config.k8s.io/v1beta1";
      kind = "KubeletConfiguration";
      # D289: the kubelet stops every pod the moment a shutdown begins and
      # asks no PodDisruptionBudget. A worker that moves its pods away
      # itself has that off.
      shutdownGracePeriod =
        if evictFor == null
        then "60s"
        else "0s";
      shutdownGracePeriodCriticalPods =
        if evictFor == null
        then "10s"
        else "0s";
    };
    # an agent has no admin kubeconfig: its kubelet's identity cordons
    nodeKubeconfig =
      if isServer
      then kubeconfigPath
      else "${dataDir}/agent/kubelet.kubeconfig";
    head = ''
      export KUBECONFIG=${nodeKubeconfig}
      mkdir -p ${state}
      kubectl() { command kubectl --request-timeout=10s "$@"; }
      # quoted: a machine may be named like a command (shellcheck SC2209)
      node="${nodeName}"
    '';
    stop = pkgs.writeShellApplication {
      name = "${namePrefix}-drain-stop";
      runtimeInputs = [pkgs.kubectl pkgs.coreutils pkgs.jq pkgs.systemd];
      text = ''
        ${head}
        echo "shutdown: draining $node"
        if [ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}' 2>/dev/null)" = true ]; then
          echo "already cordoned by someone else: no marker, the next boot leaves it"
        elif kubectl cordon "$node" >/dev/null; then
          touch ${state}/cordoned
          echo cordoned
        else
          echo "cordon failed" >&2
        fi
        ${
          if isServer
          then ''
            if timeout 75 kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=60s; then
              echo drained
            else
              echo "the drain is not complete after 60 s (a PodDisruptionBudget?): the shutdown goes on" >&2
            fi
          ''
          else if evictFor != null
          then evict
          else ''
            echo "an agent: the kubelet's graceful shutdown stops the pods"
          ''
        }
      '';
    };
    watch = pkgs.writeShellApplication {
      name = "${namePrefix}-drain-watch";
      runtimeInputs = [pkgs.systemd pkgs.coreutils];
      text = ''
        echo armed
        while read -r line; do
          case "$line" in
            *true*)
              ${lib.getExe stop} || true
              echo "lock released"
              exit 0
              ;;
          esac
        done < <(busctl monitor --system --json=short --match "type='signal',interface='org.freedesktop.login1.Manager',member='PrepareForShutdown'")
      '';
    };
    start = pkgs.writeShellApplication {
      name = "${namePrefix}-drain-start";
      runtimeInputs = [pkgs.kubectl pkgs.coreutils pkgs.gnugrep];
      text = ''
        ${head}
        if [ ! -e ${state}/cordoned ]; then
          echo "no marker: nothing to undo"
          exit 0
        fi
        echo "marker found: waiting for the node to be Ready"
        for _ in $(seq 1 120); do
          kubectl get node "$node" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -x True >/dev/null && break
          sleep 3
        done
        if kubectl uncordon "$node" >/dev/null; then
          rm -f ${state}/cordoned
          echo uncordoned
        else
          echo "uncordon failed" >&2
          exit 1
        fi
      '';
    };
  in {
    # The kubelet reads the drop-ins of this directory (k3s and rke2
    # start it with `--config-dir`); the flags take no shutdown period.
    # `f+` writes the file at every boot. `C+` keeps one that is there: an
    # old one, or the empty one a power cut leaves, with which no kubelet
    # starts (D282).
    systemd.tmpfiles.rules = [
      "d ${dataDir}/agent/etc/kubelet.conf.d 0755 root root -"
      "f+ ${dataDir}/agent/etc/kubelet.conf.d/90-clan-shutdown.conf 0644 root root - ${shutdownConf}"
    ];
    # the kubelet's inhibitor and the server's drain both need more
    # than logind's 5 s
    services.logind.settings.Login.InhibitDelayMaxSec = lib.mkDefault (
      if evictFor == null
      then 150
      else evictFor + 150
    );
    systemd.services = {
      "${namePrefix}-drain" = {
        description = "Uncordon the node after a planned reboot that cordoned it";
        wantedBy = ["multi-user.target"];
        after = [runtimeUnit];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = lib.getExe start;
          TimeoutStartSec = 420;
          Restart = "on-failure";
          RestartSec = 30;
        };
      };
      "${namePrefix}-drain-watch" = {
        description = "Drain the node before a planned shutdown (a delay inhibitor)";
        wantedBy = ["multi-user.target"];
        after = [
          runtimeUnit
          "${namePrefix}-drain.service"
        ];
        serviceConfig = {
          ExecStart = "${pkgs.systemd}/bin/systemd-inhibit --what=shutdown --mode=delay --who=${namePrefix}-drain --why=drain ${lib.getExe watch}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
    };
  };

  # D282: a worker whose Node is gone (deleted, or it stopped between its
  # certificate and its Node) joins with its token again. The distro means
  # to do so by itself, but sends its second request without a body
  # (k3s-io/k3s#15187) and then tries for ever. So before it starts: where
  # the API says that the Node does not exist, the kubelet's certificate
  # goes. Any other answer, or none, changes nothing.
  mkRejoin = {
    pkgs,
    namePrefix,
    nodeName,
    dataDir,
    runtimeUnit,
    # the API's front on this node
    apiUrl,
  }: let
    agent = "${dataDir}/agent";
    rejoin = pkgs.writeShellApplication {
      name = "${namePrefix}-rejoin";
      runtimeInputs = [pkgs.kubectl pkgs.coreutils];
      text = ''
        [ -s ${agent}/client-kubelet.crt ] || exit 0
        # quoted: a machine may be named like a command (shellcheck SC2209)
        node="${nodeName}"
        export KUBECONFIG=/dev/null
        # HAProxy may only be starting
        for _ in 1 2 3 4 5; do
          if answer=$(kubectl --server=${apiUrl} --certificate-authority=${agent}/server-ca.crt \
            --client-certificate=${agent}/client-kubelet.crt --client-key=${agent}/client-kubelet.key \
            --request-timeout=3s get node "$node" -o name 2>&1); then
            exit 0
          fi
          case "$answer" in
            *"(NotFound)"*)
              echo "the cluster has no Node $node: it joins with its token again"
              rm -f ${agent}/client-kubelet.crt ${agent}/client-kubelet.key
              exit 0
              ;;
          esac
          sleep 1
        done
        echo "the API does not say whether the Node $node exists: nothing changed"
      '';
    };
  in {
    systemd.services.${lib.removeSuffix ".service" runtimeUnit}.serviceConfig.ExecStartPre = lib.mkAfter ["-${lib.getExe rejoin}"];
  };

  # specs/site.md §4.2 (D148, D170): a node of an `hcloud` site writes
  # its two pod blocks into `spec.podCIDRs` of its own Node, with the
  # kubelet's identity. No allocator runs in such a cluster, and Cilium
  # (Kubernetes IPAM, both blocks required) starts no pod before the
  # blocks are there. The API takes the field once: the unit only ever
  # sets an empty field. A Node that holds other blocks than the ones
  # this node computes (its address changed under a Node that lived on)
  # is refused and reported: the provider routes the computed block,
  # not the stored one. Deleting the Node object is the way to renumber.
  mkPodBlocks = {
    pkgs,
    namePrefix,
    nodeName,
    dataDir,
    # the distro unit of this node
    runtimeUnit,
    # [ "<IPv4 block>" "<IPv6 block>" ]
    blocks,
  }: let
    unitName = "${namePrefix}-pod-blocks";
    write = pkgs.writeShellApplication {
      name = unitName;
      runtimeInputs = [pkgs.kubectl pkgs.coreutils pkgs.jq];
      text = ''
        export KUBECONFIG=${dataDir}/agent/kubelet.kubeconfig
        kubectl() { command kubectl --request-timeout=10s "$@"; }
        # quoted: a machine may be named like a command (shellcheck SC2209)
        node="${nodeName}"
        # the unit's environment: [ "<IPv4 block>", "<IPv6 block>" ]
        wanted=$(jq -c . <<<"$POD_BLOCKS")
        held=
        for _ in $(seq 1 150); do
          if held=$(kubectl get node "$node" -o json 2>/dev/null | jq -ce '.spec.podCIDRs // []'); then
            break
          fi
          held=
          sleep 2
        done
        if [ -z "$held" ]; then
          echo "the Node object $node does not answer yet" >&2
          exit 1
        fi
        if [ "$held" = "$wanted" ]; then
          echo "the Node holds its blocks: $held"
          exit 0
        fi
        if [ "$held" != "[]" ]; then
          echo "REFUSED: the Node $node holds the pod blocks $held, and this node computes $wanted from its addresses. A Node's blocks are written once; the provider routes the computed ones. Delete the Node object to give the node its blocks again." >&2
          exit 3
        fi
        kubectl patch node "$node" --type=merge -p "$(jq -cn --argjson blocks "$wanted" '{spec: {podCIDR: $blocks[0], podCIDRs: $blocks}}')" >/dev/null
        echo "wrote the pod blocks $wanted"
      '';
    };
  in {
    systemd.services.${unitName} = {
      description = "Write this node's pod blocks on its own Node object (D148)";
      wantedBy = ["multi-user.target"];
      after = [runtimeUnit];
      # a restart of the distro unit may have met a new Node object
      partOf = [runtimeUnit];
      environment.POD_BLOCKS = builtins.toJSON blocks;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = lib.getExe write;
        TimeoutStartSec = 420;
        Restart = "on-failure";
        RestartSec = 15;
        # other blocks on the Node: a retry cannot help
        RestartPreventExitStatus = 3;
      };
    };
  };

  # D151, D173: the mode of the host policy on this node. Cilium has no
  # audit switch on a policy object, and the agent-wide switch would
  # stop the pod guards too. Audit mode is an option of one endpoint,
  # the node's host (`PolicyAuditMode`), set through the agent's own API
  # socket, and upstream documents that an agent restart forgets it. So
  # a loop on the node keeps the option at what the cluster's mode says:
  # `audit` keeps it Enabled (the policy drops nothing and its verdicts
  # are logged), `enforce` keeps it Disabled (a node that was in audit
  # mode enforces without an agent restart). It asks the agent twice a
  # second and writes only when the option differs.
  mkHostPolicyMode = {
    pkgs,
    namePrefix,
    # "audit" or "enforce"
    mode,
    # the distro unit of this node
    runtimeUnit,
  }: let
    unitName = "${namePrefix}-host-policy-mode";
    keep = pkgs.writeShellApplication {
      name = unitName;
      runtimeInputs = [pkgs.curl pkgs.jq pkgs.coreutils];
      text = ''
        case "''${1:-}" in
          audit) wanted=Enabled ;;
          enforce) wanted=Disabled ;;
          *)
            echo "usage: ${unitName} audit|enforce" >&2
            exit 2
            ;;
        esac
        socket=/var/run/cilium/cilium.sock
        api() { curl -sf --max-time 5 --unix-socket "$socket" "$@"; }
        said=
        id=
        # One request a round while the host endpoint keeps its id: the
        # id is looked up again when its config stops answering (a new
        # agent numbers its endpoints again).
        while :; do
          if [ -S "$socket" ]; then
            if [ -z "$id" ]; then
              id=$(api http://localhost/v1/endpoint | jq -er '[.[] | select((.status.labels["security-relevant"] // []) | index("reserved:host")) | .id][0] // empty') || id=
            fi
            if [ -n "$id" ] && have=$(api "http://localhost/v1/endpoint/$id/config" | jq -er '[.. | objects | .PolicyAuditMode? // empty][0] // empty'); then
              if [ "$have" != "$wanted" ]; then
                # (the agent answers a write with an error while it still
                # restores its endpoints; the next round reads what holds)
                code=$(curl -s --max-time 5 --unix-socket "$socket" -o /dev/null -w '%{http_code}' -X PATCH -H 'Content-Type: application/json' -d "{\"options\":{\"PolicyAuditMode\":\"$wanted\"}}" "http://localhost/v1/endpoint/$id/config") || code=000
                case "$code" in
                  2*) echo "host endpoint $id: PolicyAuditMode $have -> $wanted ($1)" ;;
                  *) echo "host endpoint $id: PolicyAuditMode is $have; the agent answered $code to the write of $wanted ($1)" >&2 ;;
                esac
                said=
              elif [ -z "$said" ]; then
                echo "host endpoint $id: PolicyAuditMode is $wanted ($1)"
                said=1
              fi
            else
              id=
            fi
          else
            id=
          fi
          sleep 0.5
        done
      '';
    };
  in {
    systemd.services.${unitName} = {
      description = "Keep the audit mode of Cilium's host policy on this node (D173)";
      wantedBy = ["multi-user.target"];
      after = [runtimeUnit];
      serviceConfig = {
        ExecStart = "${lib.getExe keep} ${mode}";
        Restart = "always";
        RestartSec = 2;
      };
      unitConfig.StartLimitIntervalSec = 0;
    };
  };

  # DP-K1, DP-K10: the guard policies as files in Cilium's static policy
  # directory, on every node. The agent mounts the directory read-only
  # (type Directory: without it the agent does not start, so a node
  # never runs pods without its guards) and loads every policy file in
  # it. Real files, written by a rename: the agent sees this mount only
  # and must never read half a file.
  mkStaticPolicies = {
    pkgs,
    namePrefix,
    directory,
    # [{ name; object; }]
    policies,
    # the distro unit of this node
    runtimeUnit,
  }: let
    unitName = "${namePrefix}-static-policies";
    files =
      map (policy: {
        inherit (policy) name;
        file = pkgs.writeText "${policy.name}.yaml" (builtins.toJSON policy.object);
      })
      policies;
  in {
    systemd.tmpfiles.rules = ["d ${directory} 0755 root root -"];
    systemd.services.${unitName} = {
      description = "The cluster's guard policies as files for Cilium (DP-K10)";
      wantedBy = [
        "multi-user.target"
        runtimeUnit
      ];
      before = [runtimeUnit];
      after = ["systemd-tmpfiles-setup.service"];
      restartTriggers = map (entry: entry.file) files;
      path = [pkgs.coreutils];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        mkdir -p ${directory}
        ${lib.concatMapStrings (entry: ''
            install -m 0644 ${entry.file} ${directory}/.${entry.name}.new
            mv -f ${directory}/.${entry.name}.new ${directory}/${entry.name}.yaml
          '')
          files}
        # a guard that left the configuration leaves the directory
        for file in ${directory}/clan-*.yaml; do
          [ -e "$file" ] || continue
          case "$(basename "$file")" in
            ${lib.concatMapStringsSep "|" (entry: "${entry.name}.yaml") files}) ;;
            *) rm -f "$file" ;;
          esac
        done
      '';
    };
  };

  # The distro's registries.yaml (mirrors, auth, TLS). The file holds
  # passwords, so it is written on the machine (mode 0600) from a store
  # template without them and the password files, before the distro
  # starts; the distro reads it only at start, so a changed template
  # restarts it.
  mkRegistries = {
    pkgs,
    namePrefix,
    file,
    runtimeUnit,
    registries,
    # host -> the password file on the machine
    passwords,
  }: let
    unitName = "${namePrefix}-registries";
    template = pkgs.writeText "${namePrefix}-registries.json" (builtins.toJSON {
      mirrors =
        lib.mapAttrs (_: m:
          {endpoint = m.endpoints;}
          // lib.optionalAttrs (m.rewrite != {}) {inherit (m) rewrite;})
        registries.mirrors;
      configs =
        lib.mapAttrs (
          _: c:
            lib.optionalAttrs (c.auth.username != null) {auth.username = c.auth.username;}
            // lib.optionalAttrs (c.tls.caFile != null || c.tls.insecureSkipVerify) {
              tls =
                lib.optionalAttrs (c.tls.caFile != null) {ca_file = c.tls.caFile;}
                // lib.optionalAttrs c.tls.insecureSkipVerify {insecure_skip_verify = true;};
            }
        )
        registries.configs;
    });
  in {
    systemd.services.${unitName} = {
      description = "The distro's registries.yaml, with passwords from files";
      wantedBy = [
        "multi-user.target"
        runtimeUnit
      ];
      before = [runtimeUnit];
      restartTriggers = [template];
      path = [pkgs.jq pkgs.coreutils];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        set -eu
        out=${file}.new
        cp ${template} "$out"
        ${lib.concatStrings (lib.mapAttrsToList (host: path: ''
            jq --arg host ${lib.escapeShellArg host} --rawfile password ${lib.escapeShellArg path} \
              '.configs[$host].auth.password = ($password | rtrimstr("\n"))' "$out" > "$out.tmp"
            mv -f "$out.tmp" "$out"
          '')
          passwords)}
        chmod 0600 "$out"
        mv -f "$out" ${file}
      '';
    };
    systemd.services.${lib.removeSuffix ".service" runtimeUnit}.restartTriggers = [template];
  };

  # DP-F19, DP-K13: the datapath check on every node. Cilium falls back
  # to legacy host routing silently when a requirement is missing, and a
  # node then runs, slower and with every pod packet in netfilter. The
  # check reads what the agent RUNS from its API socket on the host
  # (`/v1/healthz`, the same data as `cilium-dbg status`; no API
  # credential, no exec) and fails visibly when it differs from the
  # profile: host routing BPF, socket LB on, the datapath mode, the
  # bandwidth manager, the CT clock source (D100). A timer runs it a minute after boot and every
  # five minutes. It never hangs: the agent gets `wait` seconds
  # (`firstWait` counted from boot while the node starts), each request
  # at most 5 s; then the unit fails with "DATAPATH CHECK FAILED" and
  # what the agent reported. It is no unit of multi-user.target, so a
  # slow first start of Cilium delays nothing.
  mkDatapathCheck = {
    pkgs,
    namePrefix,
    runtimeUnit,
    # { hostRouting; socketLB; datapathMode; bandwidthManager; congestionControl; clockSource; }
    expect,
    socket ? "/var/run/cilium/cilium.sock",
    firstWait ? 1200,
    wait ? 120,
  }: let
    unitName = "${namePrefix}-datapath-check";
    script = pkgs.writeShellApplication {
      name = unitName;
      runtimeInputs = [pkgs.curl pkgs.jq pkgs.coreutils];
      text = ''
        uptime=$(cut -d. -f1 /proc/uptime)
        budget=${toString wait}
        if [ $((${toString firstWait} - uptime)) -gt "$budget" ]; then
          budget=$((${toString firstWait} - uptime))
        fi
        deadline=$((SECONDS + budget))
        status=""
        while :; do
          if status=$(curl -sf --max-time 5 --unix-socket ${socket} http://localhost/v1/healthz); then
            break
          fi
          if [ "$SECONDS" -ge "$deadline" ]; then
            echo "DATAPATH CHECK FAILED: the Cilium agent did not answer on ${socket} within ''${budget}s" >&2
            exit 1
          fi
          sleep 5
        done
        got=$(jq -c \
          '{hostRouting: (.routing["intra-host-routing-mode"] // "unknown"),
            socketLB: (.["kube-proxy-replacement"].features.socketLB.enabled // false),
            datapathMode: (.["datapath-mode"] // "unknown"),
            bandwidthManager: (.["bandwidth-manager"].enabled // false),
            congestionControl: (if (.["bandwidth-manager"].enabled // false) then (.["bandwidth-manager"].congestionControl // "unknown") else "none" end),
            clockSource: (.["clock-source"].mode // "unknown")}' \
          <<<"$status")
        want=${lib.escapeShellArg (builtins.toJSON expect)}
        if [ "$(jq -S -c . <<<"$got")" != "$(jq -S -c . <<<"$want")" ]; then
          echo "DATAPATH CHECK FAILED: the Cilium agent runs $got, the profile is $want (DP-F19)" >&2
          exit 1
        fi
        echo "datapath ok: $got"
      '';
    };
  in {
    systemd.services.${unitName} = {
      description = "Cilium runs the profile's datapath: BPF host routing, socket LB (DP-F19)";
      after = [runtimeUnit];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe script;
        TimeoutStartSec = firstWait + 60;
      };
    };
    systemd.timers.${unitName} = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnBootSec = "1min";
        OnUnitActiveSec = "5min";
      };
    };
  };

  # The state beacon (SPEC.md D78, specs/kube.md): every
  # member answers one word on <node address>:<port> and closes:
  #   data    <dataDir>/server/db/etcd exists (a failed join leaves it
  #           too: the answer then errs to the safe side);
  #   joined  <dataDir>/agent/client-kubelet.crt exists;
  #   empty   neither.
  # Socket activated: it answers whether the distro unit runs or not
  # (a stopped server still says `data`). It carries no secret; the
  # firewall row `state-beacon` opens it to the servers only. The
  # service is root (the data directories are root's, mode 0700) in a
  # read-only sandbox with no capabilities and no network of its own.
  mkStateBeacon = {
    pkgs,
    namePrefix,
    dataDir,
    # the node's addresses (plain, IPv6 without brackets)
    addresses,
    port,
  }: let
    unitName = "${namePrefix}-state";
    bracket = a:
      if lib.hasInfix ":" a
      then "[${a}]"
      else a;
  in {
    systemd.sockets."${unitName}" = {
      description = "The cluster state beacon: one word about this member's data";
      wantedBy = ["sockets.target"];
      socketConfig = {
        # no address known (a tailnet): every one, the firewall limits it
        ListenStream =
          if addresses == []
          then "[::]:${toString port}"
          else map (a: "${bracket a}:${toString port}") addresses;
        # the node addresses live on the fabric loopback, which IfState
        # creates after the socket units start
        FreeBind = true;
        Accept = true;
        MaxConnections = 8;
      };
    };
    systemd.services."${unitName}@" = {
      description = "Answer the cluster state beacon";
      # the suites point it at another directory in a drop-in
      environment.STATE_DATA_DIR = dataDir;
      serviceConfig = {
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        ExecStart = pkgs.writeShellScript unitName ''
          if [ -d "$STATE_DATA_DIR/server/db/etcd" ]; then
            echo data
          elif [ -e "$STATE_DATA_DIR/agent/client-kubelet.crt" ]; then
            echo joined
          else
            echo empty
          fi
        '';
        RuntimeMaxSec = 10;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        PrivateNetwork = true;
        RestrictAddressFamilies = "AF_UNIX";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = "@system-service";
        MemoryDenyWriteExecute = true;
        LockPersonality = true;
      };
    };
  };

  # The init decider (SPEC.md D78, specs/kube.md; it replaces
  # the first-server guard of round G11). On the `clusterInit` server,
  # before the server starts: founding a cluster needs a positive "I
  # remember no cluster" from EVERY other member (its state beacon). A
  # closed port proves nothing: a peer whose service is down still
  # answers `data`.
  #   - the rejoin marker (created by the operator after `kubectl delete
  #     node <this>` on a live server) becomes a drop-in that makes this
  #     server join the live cluster;
  #   - a drop-in present: this server is a joiner, start (probe P4: the
  #     first starts fail until HAProxy has a backend; the decider runs
  #     again at each start and never removes the drop-in);
  #   - etcd data present AND the started mark (written after a good
  #     start of this server): start. An etcd directory without the mark
  #     is a failed join or a crash before the first good start: it proves
  #     no cluster, so the members are asked as if it were absent (a
  #     failed join made clusterInit must not found a second cluster);
  #   - the found marker (created by the operator who knows no cluster is
  #     alive): start once, the marker is removed;
  #   - any member answers `data` or `joined`: refuse, naming the members
  #     and the rejoin;
  #   - every member answers `empty`: found;
  #   - a member is silent until the deadline: refuse, naming the found
  #     marker. Fail closed.
  mkInitGuard = {
    pkgs,
    namePrefix,
    beforeUnit,
    etcdDir,
    # every other member's address (servers and agents; plain)
    peers,
    # members found at run time instead (lib/tailnet-peers)
    peersFile ? null,
    beaconPort,
    # created by the operator to found a cluster without the answers
    foundMark,
    # created by the operator to rejoin the live cluster
    rejoinMark,
    # written after every good start of the server while it has etcd data
    startedMark,
    # the drop-in that makes this server a joiner
    rejoinDropin,
    # the distro reads `cluster-init` (k3s): the drop-in turns it off
    clusterInitKey,
    # this server's own join URL (its loopback HAProxy front)
    joinUrl,
    # seconds to wait for every member to answer
    waitSeconds ? 300,
  }: let
    unitName = "${namePrefix}-init-guard";
    bin = "${pkgs.coreutils}/bin";
  in {
    systemd.services."${unitName}" = {
      description = "Found a cluster only when no member remembers one";
      before = [beforeUnit];
      requiredBy = [beforeUnit];
      # the members are fabric addresses: IfState and FRR come first
      after =
        [
          "network-online.target"
          "ifstate.service"
          "frr.service"
        ]
        ++ lib.optional (peersFile != null) "tailnet-peers.service";
      wants = ["network-online.target"];
      # the suites override these in a drop-in to run the decider beside
      # a live cluster
      environment = {
        INIT_GUARD_ETCD_DIR = etcdDir;
        INIT_GUARD_STARTED = startedMark;
        INIT_GUARD_PEERS = lib.concatStringsSep " " peers;
        INIT_GUARD_BEACON_PORT = toString beaconPort;
        INIT_GUARD_FOUND = foundMark;
        INIT_GUARD_REJOIN_MARK = rejoinMark;
        INIT_GUARD_REJOIN_DROPIN = rejoinDropin;
        INIT_GUARD_JOIN_URL = joinUrl;
        INIT_GUARD_WAIT = toString waitSeconds;
      };
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
        ExecStart = pkgs.writeShellScript unitName ''
          set -u
          export LC_ALL=C
          if [ -e "$INIT_GUARD_REJOIN_MARK" ]; then
            ${bin}/mkdir -p "$(${bin}/dirname "$INIT_GUARD_REJOIN_DROPIN")"
            printf 'server: %s\n${lib.optionalString clusterInitKey "cluster-init: false\\n"}' "$INIT_GUARD_JOIN_URL" > "$INIT_GUARD_REJOIN_DROPIN"
            ${bin}/rm -f "$INIT_GUARD_REJOIN_MARK"
            echo "${unitName}: $INIT_GUARD_REJOIN_MARK: this server joins the live cluster through $INIT_GUARD_JOIN_URL ($INIT_GUARD_REJOIN_DROPIN)" >&2
          fi
          if [ -e "$INIT_GUARD_REJOIN_DROPIN" ]; then
            exit 0
          fi
          if [ -d "$INIT_GUARD_ETCD_DIR" ] && [ -e "$INIT_GUARD_STARTED" ]; then
            exit 0
          fi
          if [ -d "$INIT_GUARD_ETCD_DIR" ]; then
            echo "${unitName}: $INIT_GUARD_ETCD_DIR exists, but this server never started with it ($INIT_GUARD_STARTED is missing): a failed join or a crash before the first start. Asking the members." >&2
          fi
          if [ -e "$INIT_GUARD_FOUND" ]; then
            echo "${unitName}: $INIT_GUARD_FOUND exists: founding a new cluster without the members' answers" >&2
            ${bin}/rm -f "$INIT_GUARD_FOUND"
            exit 0
          fi
          deadline=$(( $(${bin}/date +%s) + INIT_GUARD_WAIT ))
          while :; do
            silent=""
            remembered=""
            ${lib.optionalString (peersFile != null) ''
            # unread, the list is no proof that nobody is there
            INIT_GUARD_PEERS=$(${lib.getExe pkgs.jq} -er 'if .self.ipv4 then [.peers[].ipv4] | join(" ") else error("no answer") end' ${peersFile}) || silent=" ${peersFile}"
          ''}
            for peer in $INIT_GUARD_PEERS; do
              answer=$(${bin}/timeout 5 ${pkgs.bash}/bin/bash -c 'exec 3<>"/dev/tcp/$1/$2" && read -r -t 4 a <&3 && echo "$a"' _ "$peer" "$INIT_GUARD_BEACON_PORT" 2>/dev/null)
              case "$answer" in
                empty) ;;
                data | joined) remembered="$remembered $peer($answer)" ;;
                *) silent="$silent $peer" ;;
              esac
            done
            if [ -n "$remembered" ]; then
              echo "${unitName}: this is the clusterInit server and it has no etcd data, but these members remember a cluster:$remembered. Not founding a second one. To rejoin: on a live server run 'kubectl delete node <this node>', then create $INIT_GUARD_REJOIN_MARK here and restart ${beforeUnit}. To restore instead, use the distro's cluster-reset with a snapshot." >&2
              exit 1
            fi
            if [ -z "$silent" ]; then
              exit 0
            fi
            if [ "$(${bin}/date +%s)" -ge "$deadline" ]; then
              echo "${unitName}: this is the clusterInit server and it has no etcd data, and these members did not answer for $INIT_GUARD_WAIT s:$silent. A cluster may be alive behind them. If no cluster exists, create $INIT_GUARD_FOUND and restart ${beforeUnit}." >&2
              exit 1
            fi
            ${bin}/sleep 3
          done
        '';
      };
    };
  };

  # The started mark (D78, R8 of review 2026-12-08), on EVERY server:
  # after a good start (the distro units are Type=notify) this server's
  # etcd data is a cluster's. Every server writes it, so a server made
  # `clusterInit` later (the "writer lost" runbook) has its mark and its
  # init guard starts it. `-`: a failed write never fails the server.
  mkStartedMark = {
    pkgs,
    namePrefix,
    # the distro's server unit, e.g. "k3s.service"
    serverUnit,
    etcdDir,
    startedMark,
  }: {
    systemd.services."${lib.removeSuffix ".service" serverUnit}".serviceConfig.ExecStartPost = [
      "-${pkgs.writeShellScript "${namePrefix}-started" ''
        if [ -d ${lib.escapeShellArg etcdDir} ]; then
          ${pkgs.coreutils}/bin/touch ${lib.escapeShellArg startedMark}
        fi
      ''}"
    ];
  };

  # The token stamp (T4, SPEC.md D78, specs/kube.md): after a
  # good start a server records the hash of its server token; at the next
  # start, when it has etcd data, a different token var is refused with
  # the runbook line. Without it the distro fails later and less clearly
  # (the datastore holds the old token), on every server at its next
  # restart. The running server is never touched.
  mkTokenStamp = {
    pkgs,
    namePrefix,
    # e.g. "k3s.service"
    serverUnit,
    distroName,
    etcdDir,
    tokenFile,
    stampFile,
  }: let
    unitName = "${namePrefix}-token-stamp";
    coreutils = "${pkgs.coreutils}/bin";
    hash = "${coreutils}/sha256sum < \"$TOKEN\" | ${coreutils}/cut -d' ' -f1";
    env = ''
      TOKEN=${lib.escapeShellArg tokenFile}
      STAMP=${lib.escapeShellArg stampFile}
    '';
  in {
    systemd.services = {
      "${unitName}" = {
        description = "Refuse a server start with a server token the cluster does not hold";
        before = [serverUnit];
        requiredBy = [serverUnit];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript unitName ''
            set -u
            ${env}
            if [ ! -d ${lib.escapeShellArg etcdDir} ] || [ ! -e "$STAMP" ]; then
              exit 0
            fi
            if [ "$(${hash})" = "$(${coreutils}/cat "$STAMP")" ]; then
              exit 0
            fi
            echo "${unitName}: the server token var changed since this server last started with its etcd data. The cluster holds the old token, so the server would fail later and less clearly. To rotate: on a live server run '${distroName} token rotate --new-token=<the new token>', then remove $STAMP here and restart ${serverUnit}. To keep the cluster's token, deploy the old var again." >&2
            exit 1
          '';
        };
      };
      # after a good start (the distro units are Type=notify): record
      # the token this server runs with. `-`: a failed write never fails
      # the server. Root only: the hash of a secret is nobody else's
      # business (K30).
      "${lib.removeSuffix ".service" serverUnit}".serviceConfig.ExecStartPost = [
        "-${pkgs.writeShellScript "${unitName}-write" ''
          set -eu
          umask 077
          ${env}
          ${coreutils}/mkdir -p "$(${coreutils}/dirname "$STAMP")"
          ${hash} > "$STAMP.tmp"
          ${coreutils}/mv -f "$STAMP.tmp" "$STAMP"
        ''}"
      ];
    };
  };

  mkPkiSync = {
    pkgs,
    # config.clan.core.vars.generators."kube-pki-<instance>"
    pkiGenerator,
    # e.g. "/var/lib/rancher/rke2/server/tls"
    tlsDir,
    # e.g. "rke2-server.service"
    beforeUnit,
    # unit name prefix, e.g. "rke2-<instance>" -> rke2-<instance>-pki-sync-tls
    namePrefix,
  }: let
    unitName = "${namePrefix}-pki-sync-tls";
    # K10: a CA set that differs from the live one goes here, never into
    # the live TLS dir (the layout `rke2 certificate rotate-ca --path`
    # reads).
    stagedDir = "${tlsDir}-staged";
    coreutils = "${pkgs.coreutils}/bin";
    files = [
      {
        from = "server-ca.crt";
        to = "server-ca.crt";
        mode = "644";
      }
      {
        from = "server-ca.key";
        to = "server-ca.key";
        mode = "600";
      }
      {
        from = "client-ca.crt";
        to = "client-ca.crt";
        mode = "644";
      }
      {
        from = "client-ca.key";
        to = "client-ca.key";
        mode = "600";
      }
      {
        from = "request-header-ca.crt";
        to = "request-header-ca.crt";
        mode = "644";
      }
      {
        from = "request-header-ca.key";
        to = "request-header-ca.key";
        mode = "600";
      }
      {
        from = "etcd-peer-ca.crt";
        to = "etcd/peer-ca.crt";
        mode = "644";
      }
      {
        from = "etcd-peer-ca.key";
        to = "etcd/peer-ca.key";
        mode = "600";
      }
      {
        from = "etcd-server-ca.crt";
        to = "etcd/server-ca.crt";
        mode = "644";
      }
      {
        from = "etcd-server-ca.key";
        to = "etcd/server-ca.key";
        mode = "600";
      }
      {
        from = "service.key";
        to = "service.key";
        mode = "600";
      }
    ];
    installInto = dir:
      pkgs.lib.concatMapStringsSep "\n" (
        f: "${coreutils}/install -Dm${f.mode} ${pkiGenerator.files.${f.from}.path} \"${dir}/${f.to}\""
      )
      files;
  in {
    # No path unit (K10): the probe rke2-probe-pki-sync showed that a CA
    # copied into the live TLS dir of a running server makes its next
    # start fatal ("newer than datastore and could cause a cluster
    # outage"). The sync runs before every server start instead.
    systemd.services."${unitName}" = {
      description = "Install the pre-generated custom CAs before the first server start; stage a changed set";
      wantedBy = ["multi-user.target"];
      before = [beforeUnit];
      requiredBy = [beforeUnit];
      # The server CA key is a SECRET var file: its .path is the runtime
      # deployment path (/run/secrets/...). An assertion, not a
      # condition: a skipped condition satisfies `requiredBy`, and the
      # server would then start and generate CAs of its own, which no
      # other node trusts (specs/gateway.md §16.3).
      unitConfig.AssertPathExists = pkiGenerator.files."server-ca.key".path;
      serviceConfig = {
        Type = "oneshot";
        User = "root";
        ExecStart = pkgs.writeShellScript unitName ''
          set -euo pipefail
          TLS_DIR="${tlsDir}"
          STAGED_DIR="${stagedDir}"
          ${coreutils}/rm -rf "$STAGED_DIR"
          ${coreutils}/mkdir -p "$STAGED_DIR/etcd"
          ${coreutils}/chmod 700 "$STAGED_DIR" "$STAGED_DIR/etcd"
          ${installInto "$STAGED_DIR"}
          if [ ! -e "$TLS_DIR/server-ca.crt" ]; then
            # First start of this server: the vars CAs become the live set.
            ${coreutils}/mkdir -p "$TLS_DIR/etcd"
            ${coreutils}/chmod 700 "$TLS_DIR" "$TLS_DIR/etcd"
            ${coreutils}/cp -a "$STAGED_DIR/." "$TLS_DIR/"
            ${coreutils}/rm -rf "$STAGED_DIR"
            exit 0
          fi
          changed=""
          ${pkgs.lib.concatMapStringsSep "\n" (f: ''
              if ! ${pkgs.diffutils}/bin/cmp -s "$STAGED_DIR/${f.to}" "$TLS_DIR/${f.to}"; then
                changed="$changed ${f.to}"
              fi'')
            files}
          if [ -z "$changed" ]; then
            ${coreutils}/rm -rf "$STAGED_DIR"
            exit 0
          fi
          # The live CAs stay; the server keeps the datastore's set.
          echo "${unitName}: the clan vars CAs differ from the live ones ($changed). The live set stays; the vars set is staged in $STAGED_DIR. To rotate, follow the CA rotation runbook: rke2 certificate rotate-ca --path=$STAGED_DIR" >&2
        '';
      };
    };
  };
}
