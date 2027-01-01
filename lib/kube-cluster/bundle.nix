# The kubenix bootstrap bundle renderer (D26 layer 2, D40).
#
# mkBundle produces, per cluster instance, ONE multi-document YAML bundle:
# the artifact flake's committed Cilium base manifest (imported with the
# pure-Nix YAML subset parser — zero IFD, D26) merged with per-cluster
# variation in kubenix's typed resource tree, plus the clan-rendered CRs
# (CiliumPodIPPool, CiliumLoadBalancerIPPool, the clan CoreDNS).
#
# Per-cluster variation lands as module merges over the imported objects:
# the cilium-config ConfigMap data, the agent/operator KUBERNETES_SERVICE_*
# env (KPR endpoint), operator replicas, and the CRs. Helm values are never
# re-run (that would be IFD); `cilium.helmValues` is the admin override
# hatch, merged into the profile tree post-profile and translated to
# ConfigMap/env patches by profilePatches. Helm-value keys with no known
# layer-2 translation throw — re-running the chart for arbitrary values is
# the artifact flake's update-time job (D26 layer 1).
#
# Post-merge invariant validation (§6.4) runs on the FINAL rendered objects
# and throws at eval on violation.
{lib}: let
  yaml = import ./yaml.nix {inherit lib;};
  bgpLib = import ./bgp.nix {inherit lib;};
  meshLib = import ./mesh.nix {inherit lib;};

  boolStr = b:
    if b
    then "true"
    else "false";

  # Deep-remove nulls (helm emits e.g. `annotations:` explicitly; kubenix
  # strips nulls at render anyway, and null attrs conflict with kubenix's
  # api.defaults merging).
  stripNulls = v:
    if builtins.isAttrs v
    then lib.mapAttrs (_: stripNulls) (lib.filterAttrs (_: x: x != null) v)
    else if builtins.isList v
    then map stripNulls v
    else v;

  # k8s Quantities (resources limits/requests) must be strings in the
  # typed tree; the k8s API accepts both. Stringify numeric leaves there.
  stringifyQuantities = v:
    if builtins.isAttrs v
    then
      lib.mapAttrs (
        k: val:
          if (k == "limits" || k == "requests") && builtins.isAttrs val
          then
            lib.mapAttrs (_: q:
              if builtins.isInt q || builtins.isFloat q
              then toString q
              else q)
            val
          else stringifyQuantities val
      )
      v
    else if builtins.isList v
    then map stringifyQuantities v
    else v;

  # Normalize a parsed document for the typed tree: kubenix's generated
  # list-with-merge-key coercion requires Service ports to carry a
  # protocol; the k8s API defaults it to TCP, so filling it is a no-op
  # against the apiserver. ConfigMap data values must be strings — layer 2
  # stringifies boolean and integer values from the base manifest
  # (`true`/`false`, never Nix's `toString` "1"/"").
  normalizeDoc = obj: let
    stripped = stringifyQuantities (stripNulls obj);
  in
    if stripped.kind or null == "Service" && stripped.spec ? ports
    then
      lib.recursiveUpdate stripped {
        spec.ports = map (p: {protocol = "TCP";} // p) stripped.spec.ports;
      }
    else if stripped.kind or null == "ConfigMap" && stripped.data or null != null
    then
      stripped
      // {
        data =
          lib.mapAttrs (
            _: v:
              if builtins.isBool v
              then boolStr v
              else if builtins.isInt v
              then toString v
              else v
          )
          stripped.data;
      }
    else stripped;

  # Route one parsed document to its typed-tree address.
  docResource = obj: let
    gv = lib.splitString "/" obj.apiVersion;
    version = lib.last gv;
    group =
      if builtins.length gv == 1
      then "core"
      else builtins.head gv;
  in {
    inherit group version;
    inherit (obj) kind;
    inherit (obj.metadata) name;
    inherit obj;
  };

  # Every image reference ("repo:tag@digest") in an object tree.
  imagesOf = v:
    lib.unique (
      if builtins.isAttrs v
      then
        lib.concatMap (
          kv: let
            val = kv.value;
          in
            if kv.name == "image" && builtins.isString val
            then [val]
            else imagesOf val
        ) (lib.attrsToList v)
      else if builtins.isList v
      then lib.concatMap imagesOf v
      else []
    );
in rec {
  # exposed for the eval tests (ConfigMap data stringification)
  inherit normalizeDoc;

  # The Relay's config.yaml with this cluster's name on its
  # `cluster-name:` line; every other line stays the chart's.
  relayConfig = name: base:
    lib.concatStringsSep "\n" (
      map (line:
        if lib.hasPrefix "cluster-name:" line
        then "cluster-name: ${name}"
        else line) (lib.splitString "\n" base)
    );

  # Translate the merged Cilium profile (mkCiliumValues output, with the
  # admin's cilium.helmValues already folded in) into typed-tree patches.
  # Every value is mkForce'd so it wins over the imported base document.
  profilePatches = {
    profile,
    k8sServiceHost,
    k8sServicePort,
    native ? null,
  }: let
    # Only the per-cluster keys (cilium.nix perClusterPaths): every
    # static key is the pkgs profile's, in the base manifest (D95).
    cmData = lib.mapAttrs (_: lib.mkForce) (
      {
        "cluster-name" = profile.cluster.name;
        "cluster-id" = toString profile.cluster.id;
        "devices" = profile.devices;
        "direct-routing-device" = profile.nodePort.directRoutingDevice;
        "mtu" = toString profile.MTU;
        # D49: the native-routing CIDRs (routing is always native, D72).
        "ipv4-native-routing-cidr" = profile.ipv4NativeRoutingCIDR;
        "ipv6-native-routing-cidr" = profile.ipv6NativeRoutingCIDR;
        # D60: group-uniform
        "max-connected-clusters" = toString profile.clustermesh.maxConnectedClusters;
      }
      # D69: NodePorts only on the node addresses. Unset (an empty list)
      # keeps Cilium's default: the first address of every device.
      // lib.optionalAttrs ((profile.nodePort.addresses or []) != []) {
        "nodeport-addresses" = lib.concatStringsSep "," profile.nodePort.addresses;
      }
      # specs/site.md §4.2: the per-site keys of the `native` profile
      # (org-pkgs documentation/docs/cilium.md). On one L2 (`lan`) every
      # node installs a route to each other node's pod block by itself;
      # the IPv6 pods are a private range and leave behind the node.
      // lib.optionalAttrs (native != null) {
        "auto-direct-node-routes" = boolStr (native.kind == "lan");
        # on the tailnet tailscaled holds the routes to the other nodes' pods
        "enable-ipv6-masquerade" = boolStr (native.kind != "hcloud");
      }
    );
    # KPR's API endpoint is passed to the agent and operator as env, not
    # via the ConfigMap (cilium chart: k8sServiceHost/k8sServicePort →
    # KUBERNETES_SERVICE_HOST/PORT).
    kprEnv = {
      KUBERNETES_SERVICE_HOST.value = k8sServiceHost;
      KUBERNETES_SERVICE_PORT.value = toString k8sServicePort;
    };
  in {
    "core"."v1".ConfigMap."cilium-config".data = cmData;
    # The base manifest names the agent container "cilium-agent" — a
    # wrong key here would APPEND an imageless phantom container (the
    # apiserver rejects it: spec.template.spec.containers[0].image is
    # Required). validateBundle checks the merged result.
    "apps"."v1".DaemonSet."cilium".spec.template.spec.containers.cilium-agent.env = kprEnv;
    # The API-talking init containers need the endpoint too (the chart
    # gives it to both when k8sServiceHost is set; the artifact manifest
    # is rendered without it so the per-cluster endpoint lands here):
    # "config" (cilium-dbg build-config resolves the ConfigMap and
    # CiliumNodeConfigs via the API) and "clean-cilium-state" (agent
    # cleanup runs with a k8s client).
    "apps"."v1".DaemonSet."cilium".spec.template.spec.initContainers.config.env = kprEnv;
    "apps"."v1".DaemonSet."cilium".spec.template.spec.initContainers.clean-cilium-state.env = kprEnv;
    "apps"."v1".Deployment."cilium-operator".spec.template.spec.containers.cilium-operator.env = kprEnv;
    "apps"."v1".Deployment."cilium-operator".spec.replicas = lib.mkForce profile.operator.replicas;
    # A changed cilium-config reaches the agents: the hash on the pod
    # template rolls them, one node at a time (specs/gateway.md §16.3).
    # The datapath forwards while an agent restarts, and FRR keeps the
    # node's routes (graceful restart).
    "apps"."v1".DaemonSet."cilium".spec.template.metadata.annotations."clan.lol/cilium-config-hash" = builtins.hashString "sha256" (builtins.toJSON cmData);
  };

  # The keys of the per-cluster profile (cilium.nix mkCiliumValues): the
  # only Cilium values clanServices sets, and the only keys
  # cilium.helmValues may name. Every static value is the pkgs profile's
  # (org-pkgs pkgs/cilium/values.nix, D95), checked on the rendered
  # ConfigMap (validateBundle); an override of it throws.
  knownProfilePaths = [
    ["cluster" "name"]
    ["cluster" "id"]
    ["k8sServiceHost"]
    ["k8sServicePort"]
    ["ipv4NativeRoutingCIDR"]
    ["ipv6NativeRoutingCIDR"]
    ["devices"]
    ["nodePort" "directRoutingDevice"]
    ["nodePort" "addresses"]
    ["MTU"]
    ["operator" "replicas"]
    ["clustermesh" "maxConnectedClusters"]
  ];

  # Attr paths (dotted) present in an attrset tree.
  leafPaths = prefix: v:
    if builtins.isAttrs v
    then lib.concatMap (kv: leafPaths (prefix ++ [kv.name]) kv.value) (lib.attrsToList v)
    else [prefix];

  unsupportedHelmValues = helmValues: lib.filter (p: !(lib.elem p knownProfilePaths)) (leafPaths [] helmValues);

  # §6.4/D60 post-merge invariant validation. Runs over the FINAL rendered
  # objects (so it sees the merged result, not the intent) plus the merged
  # profile (for the assert-only invariants that have no ConfigMap key) and
  # the resolved mesh facts (apiserver placement/exposure). Throws at eval
  # on violation.
  validateBundle = {
    instanceName,
    profile,
    mesh,
    objects,
    baseObjects,
    staticPolicyPath,
    # null: the `fabric` profile. { kind }: the `native` profile of a
    # site of that kind (specs/site.md §4.2)
    native ? null,
  }: let
    cm = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") null objects;
    cmData =
      if cm == null
      then throw "kube-cluster/${instanceName}: bundle lost the cilium-config ConfigMap"
      else cm.data;

    operator =
      lib.findFirst (
        o: o.kind == "Deployment" && o.metadata.name == "cilium-operator"
      )
      null
      objects;
    operatorEnv =
      if operator == null
      then throw "kube-cluster/${instanceName}: bundle lost the cilium-operator Deployment"
      else (lib.findFirst (c: c.name == "cilium-operator") null operator.spec.template.spec.containers).env;

    agent = lib.findFirst (o: o.kind == "DaemonSet" && o.metadata.name == "cilium") null objects;
    agentContainer =
      if agent == null
      then throw "kube-cluster/${instanceName}: bundle lost the cilium DaemonSet"
      else lib.findFirst (c: c.name == "cilium-agent") null agent.spec.template.spec.containers;
    # F7: the static policy directory, as the agent mounts it
    staticVolume = lib.findFirst (v: v.name == "static-cnp") null (agent.spec.template.spec.volumes or []);
    staticMount = lib.findFirst (m: m.name == "static-cnp") null (agentContainer.volumeMounts or []);
    # The API-talking init containers (build-config resolves the ConfigMap
    # via the API; clean-cilium-state runs the agent's cleanup client).
    agentInitEnvs = map (c: map (e: e.name) c.env) (
      lib.filter (
        c:
          lib.elem c.name [
            "config"
            "clean-cilium-state"
          ]
      ) (agent.spec.template.spec.initContainers or [])
    );

    # The ClusterMesh apiserver (D60): rendered from first boot on every
    # cluster (peers may be empty).
    apiserver =
      lib.findFirst (
        o: o.kind == "Deployment" && o.metadata.name == "clustermesh-apiserver"
      )
      null
      objects;
    apiserverSvc =
      lib.findFirst (
        o: o.kind == "Service" && o.metadata.name == "clustermesh-apiserver"
      )
      null
      objects;
    apiserverContainers =
      if apiserver == null
      then throw "kube-cluster/${instanceName}: bundle lost the clustermesh-apiserver Deployment"
      else apiserver.spec.template.spec.containers;
    apiserverArgsOf = name: map (a: a) ((lib.findFirst (c: c.name == name) null apiserverContainers).args or []);
    maxConnArg = prefix: args: lib.findFirst (a: lib.hasPrefix prefix a) null args;

    # Every container in every pod template must carry a non-empty image.
    # A named-container patch that misses its target key silently APPENDS
    # an imageless phantom container, and the apiserver rejects the whole
    # workload (spec.template.spec.containers[i].image is Required).
    imageless =
      lib.concatMap (
        o: let
          t = o.spec.template.spec or null;
        in
          if t == null
          then []
          else
            map (c: "${o.kind}/${o.metadata.name}:${c.name or "?"}") (
              lib.filter (c: (c.image or "") == "") ((t.containers or []) ++ (t.initContainers or []))
            )
      )
      objects;

    # Images in the rendered bundle must be exactly the committed base
    # manifest's digest-pinned set (artifact invariant — overrides must
    # never retag/repoint images).
    renderedImages = lib.sort builtins.lessThan (imagesOf objects);
    baseImages = lib.sort builtins.lessThan (imagesOf baseObjects);

    svcType = apiserverSvc.spec.type or null;
    # D78, H22, D83: LoadBalancer on the internal VIP, the only type
    # that takes source ranges
    expectedType = "LoadBalancer";

    # A key the chart renders only when it is on reads as off.
    off = key: (cmData.${key} or "false") == "false";
    on = key: (cmData.${key} or "false") == "true";

    relayCm = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "hubble-relay-config") null objects;
    relayClusterName =
      if relayCm == null
      then null
      else let
        lines = lib.filter (lib.hasPrefix "cluster-name:") (lib.splitString "\n" relayCm.data."config.yaml");
      in
        if lines == []
        then null
        else lib.trim (lib.removePrefix "cluster-name:" (lib.head lines));

    hubbleRelay =
      lib.findFirst (
        o: o.kind == "Deployment" && o.metadata.name == "hubble-relay"
      )
      null
      objects;

    # R11: the requests the pkgs profile sets (a container without a
    # CPU request gets the smallest weight and misses its keepalives)
    requestsOf = object: container: let
      c =
        if object == null
        then null
        else lib.findFirst (x: x.name == container) null object.spec.template.spec.containers;
    in
      c != null && (c.resources.requests.cpu or null) != null && (c.resources.requests.memory or null) != null;
    # R5: Relay serves mutual TLS on 443
    relayConfigText =
      if relayCm == null
      then ""
      else relayCm.data."config.yaml";
    relayService = lib.findFirst (o: o.kind == "Service" && o.metadata.name == "hubble-relay") null objects;

    # The static profile is the pkgs profile's (D95): these checks read
    # it back from the rendered ConfigMap, so a pkgs change that breaks a
    # promise fails here, at eval.
    checks = [
      {
        ok = on "kube-proxy-replacement";
        msg = "kube-proxy-replacement must stay enabled (KPR)";
      }
      {
        ok = cmData."routing-mode" == "native";
        msg = "routing-mode must be native (D72)";
      }
      {
        ok = cmData ? "ipv4-native-routing-cidr" && cmData ? "ipv6-native-routing-cidr";
        msg = "native-routing CIDRs must render (D49)";
      }
      (
        if native == null
        then {
          ok = off "auto-direct-node-routes";
          msg = "auto-direct-node-routes=false is invariant (remote pod routes ride the transport, §6.4/D58)";
        }
        else {
          # a LAN's nodes are neighbours; a provider's routes carry the
          # blocks elsewhere
          ok =
            if native.kind == "lan"
            then on "auto-direct-node-routes" && on "enable-ipv6-masquerade"
            else if native.kind == "tailnet"
            then off "auto-direct-node-routes" && on "enable-ipv6-masquerade"
            else off "auto-direct-node-routes" && off "enable-ipv6-masquerade";
          msg = "a site of kind ${native.kind}: auto-direct-node-routes and enable-ipv6-masquerade are ${
            if native.kind == "lan"
            then "on (direct node routes on one L2; ULA pods leave behind the node, D134)"
            else if native.kind == "tailnet"
            then "off and on (tailscaled routes the blocks; ULA pods leave behind the node)"
            else "off (the provider routes the blocks; public IPv6 pods leave unchanged, D148)"
          }";
        }
      )
      {
        ok = on "install-iptables-rules";
        msg = "install-iptables-rules=true is required by Cilium KPR/BPF masquerade and the L7 proxy's TPROXY rules (iptables-nft, D55)";
      }
      {
        ok = off "enable-host-legacy-routing";
        msg = "enable-host-legacy-routing=false: BPF host routing is the only fast path (DP-F19)";
      }
      {
        ok = on "bpf-lb-sock";
        msg = "bpf-lb-sock=true: members and pods reach Services through connect() translation (DP-K13)";
      }
      {
        ok = cmData."datapath-mode" == "veth" || off "enable-bpf-tproxy";
        msg = "enable-bpf-tproxy must be false with datapath-mode ${cmData."datapath-mode"}: BPF TPROXY is incompatible with netkit";
      }
      {
        # D100: the CT clock from jiffies and per-CPU CT and NAT pools,
        # chosen at cluster creation (a later switch recreates the maps)
        ok = on "enable-bpf-clock-probe" && on "bpf-distributed-lru" && (cmData ? "bpf-map-dynamic-size-ratio");
        msg = "enable-bpf-clock-probe and bpf-distributed-lru must stay on, with dynamic map sizing (D100)";
      }
      {
        # D99: XDP would translate a ClusterIP at the driver, ahead of the
        # source filter's destination guard (DP-F21), and redirect into
        # WireGuard links, which have no driver XDP
        ok = (cmData."bpf-lb-acceleration" or "disabled") == "disabled";
        msg = "bpf-lb-acceleration must stay disabled: XDP runs ahead of the destination guard and cannot forward into WireGuard (D99)";
      }
      {
        ok = on "bpf-lb-source-range-all-types";
        msg = "bpf-lb-source-range-all-types=true: a Service's source ranges guard its NodePort too (D78)";
      }
      {
        # D78: the Service carries the members' (and peers') ranges
        ok = apiserverSvc != null && (apiserverSvc.spec.loadBalancerSourceRanges or []) != [];
        msg = "clustermesh-apiserver Service must carry loadBalancerSourceRanges (D78)";
      }
      {
        ok = on "enable-ipv4" && on "enable-ipv6";
        msg = "dual-stack stays on (invariant 2)";
      }
      {
        ok = (cmData."cni-chaining-mode" or "none") == "none" && on "cni-exclusive";
        msg = "cni.chainingMode=none + exclusive";
      }
      (
        if native == null
        then {
          ok = cmData."ipam" == "multi-pool";
          msg = "ipam must be multi-pool (D41)";
        }
        else {
          # D131: the agent takes both blocks from its Node's
          # `spec.podCIDRs` and waits for them; no agent-wide audit mode
          # (it would stop the pod guards too, D173)
          ok =
            cmData."ipam"
            == "kubernetes"
            && on "k8s-require-ipv4-pod-cidr"
            && on "k8s-require-ipv6-pod-cidr"
            && off "policy-audit-mode"
            && on "enable-ipv4-masquerade"
            && on "enable-bpf-masquerade"
            && on "enable-ip-masq-agent";
          msg = "a cluster on a site runs the native profile: ipam=kubernetes with both pod blocks required, no agent-wide policy audit mode, BPF masquerade with the ip-masq-agent (D131, D173)";
        }
      )
      {
        ok = off "enable-gateway-api" && off "enable-ingress-controller" && off "enable-envoy-config";
        msg = "Gateway API, the ingress controller and CiliumEnvoyConfig stay off: north-south L7 is never Cilium's (D1)";
      }
      {
        # D1: L7 policy rules (HTTP, DNS) through Envoy as its own
        # DaemonSet
        ok = on "enable-l7-proxy" && on "external-envoy-proxy";
        msg = "the L7 proxy stays on, with Envoy as its own DaemonSet (D1)";
      }
      {
        ok = off "enable-node-ipam" && cmData."default-lb-service-ipam" == "lbipam";
        msg = "Node IPAM stays off: every LoadBalancer address comes from an LB-IPAM pool (DP-K21)";
      }
      {
        # D41: the BGP class is the explicit-pool LB-IPAM class
        ok = on "enable-bgp-control-plane";
        msg = "enable-bgp-control-plane=true is required to register the explicit-pool LB-IPAM class (D41)";
      }
      {
        # D96: Hubble always on, with TLS from clan vars and redaction
        ok =
          on "enable-hubble"
          && off "hubble-disable-tls"
          && (cmData."hubble-listen-address" or "") == ":4244"
          && on "hubble-redact-enabled"
          && lib.all (header: lib.elem header (builtins.filter builtins.isString (builtins.split "[, \n]+" (cmData."hubble-redact-http-headers-deny" or "")))) ["Authorization" "Cookie"]
          && hubbleRelay != null;
        msg = "Hubble stays on with TLS on :4244, redaction (the Authorization and Cookie headers denied) and Relay (D96)";
      }
      {
        # F7: the guard policies on every node's disk (DP-K10) hold only
        # while the agent loads that directory and does not start without
        # it: a read-only host path of type Directory, never
        # DirectoryOrCreate (that would start pods with no guard file)
        ok =
          (cmData."static-cnp-path" or null)
          == staticPolicyPath
          && staticVolume != null
          && (staticVolume.hostPath.path or null) == staticPolicyPath
          && (staticVolume.hostPath.type or null) == "Directory"
          && staticMount != null
          && (staticMount.readOnly or false);
        msg = "the agent loads the guard policy files from ${staticPolicyPath} (static-cnp-path), a read-only host path of type Directory (F7, DP-K10)";
      }
      {
        # R11: requests, and the agent is node-critical
        ok =
          requestsOf agent "cilium-agent"
          && requestsOf operator "cilium-operator"
          && requestsOf hubbleRelay "hubble-relay"
          && (agent.spec.template.spec.priorityClassName or null) == "system-node-critical";
        msg = "the Cilium agent, operator and Relay carry CPU and memory requests, and the agent runs as system-node-critical (R11)";
      }
      {
        # R5: Relay serves the mesh's flows only to clients with a
        # certificate of the Hubble CA (mutual TLS), on 443
        ok =
          lib.hasInfix "tls-relay-server-cert-file:" relayConfigText
          && lib.hasInfix "tls-relay-client-ca-files:" relayConfigText
          && !(lib.hasInfix "disable-server-tls: true" relayConfigText)
          && relayService != null
          && map (port: port.port) relayService.spec.ports == [443];
        msg = "Hubble Relay serves mutual TLS on 443 (R5): no plaintext flows for a pod";
      }
      {
        # D96: the Relay checks the agents' certificates by cluster name
        ok = relayClusterName == cmData."cluster-name";
        msg = "hubble-relay-config cluster-name (${toString relayClusterName}) must equal cilium-config's (${cmData."cluster-name"}) (D96)";
      }
      {
        ok = cmData."max-connected-clusters" == toString profile.clustermesh.maxConnectedClusters;
        msg = "max-connected-clusters must match the mesh setting (group uniformity, D60)";
      }
      {
        # the agent rolls one node at a time (specs/gateway.md §16.3)
        ok = (agent.spec.updateStrategy.rollingUpdate.maxUnavailable or null) == 1;
        msg = "the cilium DaemonSet must roll one node at a time (maxUnavailable 1)";
      }
      {
        # Every base-manifest image reference must survive unchanged
        # (overrides may never retag/repoint them); clan-added resources
        # (e.g. the D46 CoreDNS) may add their own pinned images.
        ok = lib.all (img: lib.elem img renderedImages) baseImages;
        msg = "base manifest image references must survive byte-identical (artifact invariant; rendered: ${builtins.toJSON renderedImages})";
      }
      {
        ok = (lib.findFirst (e: e.name == "KUBERNETES_SERVICE_HOST") null operatorEnv) != null;
        msg = "cilium-operator lost its KPR endpoint env (KUBERNETES_SERVICE_HOST)";
      }
      {
        ok =
          agentContainer
          != null
          && (lib.findFirst (e: e.name == "KUBERNETES_SERVICE_HOST") null agentContainer.env) != null;
        msg = "cilium DaemonSet lost its cilium-agent container or its KPR endpoint env (KUBERNETES_SERVICE_HOST)";
      }
      {
        ok =
          builtins.length agentInitEnvs == 2 && lib.all (lib.elem "KUBERNETES_SERVICE_HOST") agentInitEnvs;
        msg = "cilium DaemonSet API-talking init containers (config, clean-cilium-state) lost their KPR endpoint env (KUBERNETES_SERVICE_HOST)";
      }
      {
        ok = imageless == [];
        msg = "every pod-template container must carry a non-empty image (imageless: ${lib.concatStringsSep ", " imageless})";
      }
      {
        # D60 placement on the upstream apiserver objects.
        ok = apiserver != null && apiserver.spec.replicas == mesh.replicas;
        msg = "clustermesh-apiserver replicas must equal the resolved placement count (${toString mesh.replicas})";
      }
      {
        ok =
          apiserver.spec.strategy.type
          == "RollingUpdate"
          && apiserver.spec.strategy.rollingUpdate.maxSurge == 0
          && apiserver.spec.strategy.rollingUpdate.maxUnavailable == 1;
        msg = "clustermesh-apiserver rolling update must be maxSurge=0 / maxUnavailable=1 (D60)";
      }
      {
        ok =
          (
            apiserver.spec.template.spec.affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution
              or []
          )
          != [];
        msg = "clustermesh-apiserver needs REQUIRED hostname anti-affinity (D60)";
      }
      {
        ok = apiserverSvc != null && svcType == expectedType;
        msg = "clustermesh-apiserver Service type must be ${expectedType} (D83)";
      }
      {
        ok = apiserverSvc != null && apiserverSvc.spec.externalTrafficPolicy == "Local";
        msg = "clustermesh-apiserver Service must keep ETP Local (D60/invariant 5)";
      }
      {
        ok =
          maxConnArg "--max-connected-clusters=" (apiserverArgsOf "apiserver")
          == "--max-connected-clusters=${toString profile.clustermesh.maxConnectedClusters}";
        msg = "apiserver container --max-connected-clusters must match the mesh setting (D60)";
      }
      {
        ok =
          maxConnArg "--max-connected-clusters=" (apiserverArgsOf "kvstoremesh")
          == "--max-connected-clusters=${toString profile.clustermesh.maxConnectedClusters}";
        msg = "kvstoremesh container --max-connected-clusters must match the mesh setting (D60)";
      }
    ];
    bad = lib.filter (c: !c.ok) checks;
  in
    if bad != []
    then
      throw "kube-cluster/${instanceName}: bootstrap bundle invariant violation(s): ${
        lib.concatMapStringsSep "; " (c: c.msg) bad
      }"
    else true;

  # The label that opts a pod, or a namespace, into traffic from outside
  # the cluster (SPEC.md D78, H21).
  outsideLabel = {
    key = "clan.lol/outside";
    value = "allow";
    # the tailnet's people and machines only (D302)
    tailnet = "tailnet";
  };

  # SPEC.md D78, specs/kube.md: no pod takes a new connection
  # from outside the cluster (`world`: every address that is no member,
  # no pod of this cluster and no mesh peer) unless it, or its namespace,
  # carries the label `clan.lol/outside`. Deny only: every pod stays
  # default-allow for the rest, and the deny is stateful (a pod's own
  # connections and their replies pass). It is the guard on a link that
  # is a Cilium device, where eBPF hands a packet to a local pod before
  # netfilter sees it (probe P1). Probe P2 proved this exact object.
  mkOutsidePolicyResource = {
    manifestLabels,
    # DP-K1, DP-F21: the `admin` leaves' exact addresses ("admin reaches
    # all"); every other sender outside the cluster stays refused
    adminSources ? [],
    # D302: `tailnet` opens a pod too, and ./bundle.nix's
    # mkTailnetPolicies says to whom
    tailnetLabel ? false,
  }: let
    values = [outsideLabel.value] ++ lib.optional tailnetLabel outsideLabel.tailnet;
    family = v6: builtins.filter (cidr: lib.hasInfix ":" cidr == v6) adminSources;
  in {
    metadata.labels = manifestLabels;
    spec = {
      description = "No pod takes traffic from outside the cluster unless it, or its namespace, is labelled ${outsideLabel.key}=${outsideLabel.value}.";
      endpointSelector.matchExpressions = [
        {
          inherit (outsideLabel) key;
          operator = "NotIn";
          inherit values;
        }
        {
          key = "io.cilium.k8s.namespace.labels.${outsideLabel.key}";
          operator = "NotIn";
          inherit values;
        }
      ];
      enableDefaultDeny = {
        ingress = false;
        egress = false;
      };
      # No exception for a scraper: it reads node ports, never a pod
      # (specs/host-services.md §3). The one exception is an `admin`
      # leaf: `world` minus its exact addresses, as CIDRs (a CIDR
      # selector selects no node and no pod, so this is `world` with
      # holes). A ClusterIP's sender is judged by the destination guard
      # ahead of Cilium (lib/guards), so both paths agree.
      ingressDeny =
        if adminSources == []
        then [{fromEntities = ["world"];}]
        else [
          {
            fromCIDRSet = [
              {
                cidr = "0.0.0.0/0";
                except = family false;
              }
              {
                cidr = "::/0";
                except = family true;
              }
            ];
          }
        ];
    };
  };

  # D302: `clan.lol/outside=tailnet`. Every sender outside the cluster but
  # the tailnet's addresses is refused; the source filter keeps those true
  # (DP-S1). The pod's own label wins over its namespace's. `except` also
  # holds the entry machines: their own policies judge them.
  mkTailnetPolicies = {
    manifestLabels,
    ranges,
    except ? [],
  }: let
    open = ranges ++ except;
    cidrSet = v6: {
      cidr =
        if v6
        then "::/0"
        else "0.0.0.0/0";
      except = builtins.filter (cidr: lib.hasInfix ":" cidr == v6) open;
    };
    policy = name: who: matchExpressions: {
      inherit name;
      metadata.labels = manifestLabels;
      spec = {
        description = "From outside the cluster only the tailnet reaches a pod ${who} ${outsideLabel.key}=${outsideLabel.tailnet}.";
        endpointSelector = {inherit matchExpressions;};
        enableDefaultDeny = {
          ingress = false;
          egress = false;
        };
        ingressDeny = [{fromCIDRSet = map cidrSet [false true];}];
      };
    };
  in [
    (policy "clan-outside-tailnet" "labelled" [
      {
        inherit (outsideLabel) key;
        operator = "In";
        values = [outsideLabel.tailnet];
      }
    ])
    (policy "clan-outside-tailnet-namespace" "of a namespace labelled" [
      {
        key = "io.cilium.k8s.namespace.labels.${outsideLabel.key}";
        operator = "In";
        values = [outsideLabel.tailnet];
      }
      {
        inherit (outsideLabel) key;
        operator = "NotIn";
        values = [outsideLabel.value];
      }
    ])
  ];

  # DP-K17: a cloud's metadata service answers every sender on the
  # link. A pod with the host's network reaches it (a cloud driver
  # needs it); no other pod does.
  metadataAddresses = ["169.254.169.254/32" "fd00:ec2::254/128"];

  # The guards that live twice (DP-K1, DP-K10): as a file on every node,
  # in Cilium's static policy directory (it holds with no API object,
  # and nobody deletes it through the API), and as an API object in the
  # bundle (visible, with the cluster's labels). One list renders both.
  #   - clan-outside-to-pods (D78): no pod takes the outside unless
  #     labelled;
  #   - clan-pods-off-limits (DP-K7, DP-K17): no pod sends to a cloud's
  #     metadata address, nor to a range another service marks as off
  #     limits (a router's zones that are no part of the fabric). A pod with the host's network is the host,
  #     not a pod: it is not selected.
  #   - clan-host-service-<name> (DP-K24): no pod reaches a host
  #     service unless its NAMESPACE is labelled `clan.lol/to-<name>=allow`
  #     (a pod label alone does not pass: whoever may create a pod could
  #     set it).
  mkGuardPolicies = {
    manifestLabels,
    offLimits ? [],
    # [{ name; port; protocol; onNode; address = { ipv4; ipv6; }; }]
    hostEndpoints ? [],
    # DP-K1, DP-F21: the `admin` leaves the pod guard admits
    adminSources ? [],
    # D193: the entry machines of the `ingress` instances on this
    # cluster, [{ machine; name; cidrs; labels; }] (gateEntries)
    ingressEntries ? [],
    # D302: the tailnet's ranges, with the private pool; null: no label
    # `tailnet`
    tailnetRanges ? null,
  }: let
    exceptions = adminSources ++ lib.concatMap (entry: entry.cidrs) ingressEntries;
    noDeny = {
      ingress = false;
      egress = false;
    };
  in
    [
      ({name = "clan-outside-to-pods";}
        // mkOutsidePolicyResource {
          inherit manifestLabels;
          adminSources = exceptions;
          tailnetLabel = tailnetRanges != null;
        })
    ]
    ++ lib.optionals (tailnetRanges != null) (mkTailnetPolicies {
      inherit manifestLabels;
      ranges = tailnetRanges;
      except = exceptions;
    })
    ++ (import ./ingress.nix {inherit lib;}).gatePolicies {
      inherit manifestLabels outsideLabel;
      entries = ingressEntries;
    }
    ++ map (endpoint: let
      ports = [
        {
          ports = [
            {
              port = toString endpoint.port;
              protocol = lib.toUpper (endpoint.protocol or "tcp");
            }
          ];
        }
      ];
    in {
      name = "clan-host-service-${endpoint.name}";
      metadata.labels = manifestLabels;
      spec = {
        description = "No pod reaches the host service ${endpoint.name} unless its namespace is labelled clan.lol/to-${endpoint.name}=allow.";
        endpointSelector.matchExpressions = [
          {
            key = "io.cilium.k8s.namespace.labels.clan.lol/to-${endpoint.name}";
            operator = "NotIn";
            values = ["allow"];
          }
        ];
        enableDefaultDeny = noDeny;
        egressDeny =
          if endpoint.onNode
          then [
            {
              toEntities = ["host" "remote-node"];
              toPorts = ports;
            }
          ]
          else [
            {
              toCIDR = ["${endpoint.address.ipv4}/32" "${endpoint.address.ipv6}/128"];
              toPorts = ports;
            }
          ];
      };
    })
    hostEndpoints
    ++ [
      {
        name = "clan-pods-off-limits";
        metadata.labels = manifestLabels;
        spec = {
          description = "No pod sends to a cloud's metadata address or to a range that a clan service marks as off limits for pods.";
          endpointSelector = {};
          enableDefaultDeny = {
            ingress = false;
            egress = false;
          };
          egressDeny = [{toCIDR = lib.unique (metadataAddresses ++ offLimits);}];
        };
      }
    ];
  # one guard policy as a whole object: the content of its file on a node
  guardPolicyObject = policy: {
    apiVersion = "cilium.io/v2";
    kind = "CiliumClusterwideNetworkPolicy";
    metadata = policy.metadata // {inherit (policy) name;};
    inherit (policy) spec;
  };

  # SPEC.md D79: rke2's CIS profile puts a NetworkPolicy in kube-system
  # that admits pods of kube-system only, so a ClusterMesh peer could
  # not reach the clustermesh-apiserver. This policy adds exactly the
  # peers: the ClusterMesh API Service's own source ranges (the members
  # and pod CIDRs of this cluster and of every peer, D78) and the node
  # entities (a front that forwards to a backend on another node hands
  # it over as that node), on the etcd port only. Policies add up: the
  # profile's policy still refuses everything else.
  meshPolicyName = "clan-clustermesh-apiserver";
  mkMeshPolicyResource = {
    manifestLabels,
    mesh,
  }: {
    metadata = {
      namespace = "kube-system";
      labels = manifestLabels;
    };
    spec = let
      peerClusters = map (peer: peer.name) (mesh.peerConfigs or []);
      etcd = [
        {
          ports = [
            {
              port = "2379";
              protocol = "TCP";
            }
          ];
        }
      ];
    in {
      description = "Who reaches clustermesh-apiserver (B8, D79): its peers on etcd (2379) only; the local cluster on every port (probes, metrics)";
      endpointSelector.matchLabels."k8s-app" = "clustermesh-apiserver";
      ingress =
        [
          {
            # a peer's KVStoreMesh before the mesh knows it (`world`)
            fromCIDR = mesh.sourceRanges;
            toPorts = etcd;
          }
          {
            # the kubelet's probes, the local agents, a scraper on a node
            fromEntities = ["cluster"];
          }
        ]
        ++ lib.optional (peerClusters != []) {
          # a peer's pods once the mesh knows their identity
          fromEndpoints = map (peer: {matchLabels."io.cilium.k8s.policy.cluster" = peer;}) peerClusters;
          toPorts = etcd;
        };
    };
  };

  # The admission policies (D78; DP-K2, DP-K3, DP-K4, DP-K21, DP-S4,
  # DP-K15). CEL inside the API server: no webhook, nothing to be down.
  # Bound in EVERY namespace, `kube-system` included, with no exemption.
  #
  # Services (`clan-service-sources`, `clan-service-local`):
  #   - Kubernetes takes `loadBalancerSourceRanges` on type LoadBalancer
  #     only, and Cilium (`bpf-lb-source-range-all-types`) enforces them
  #     on every front. So type NodePort and `externalIPs` are refused:
  #     they answer every source.
  #   - A LoadBalancer without ranges gets `defaults`: the pod CIDRs.
  #     No member list: a machine that joins later changes nothing
  #     (DP-K13). Every range must lie inside `allowed`,
  #     unless the Service names a public pool: that one may take any
  #     range (DP-K21).
  #   - `externalTrafficPolicy` is `Local`: a front never hides the
  #     sender (DP-K2). The mutating policy sets it, also over an explicit
  #     `Cluster`; the validating one requires it.
  #   - A requested address lies in the pool the Service names by
  #     `clan.lol/pool` (DP-K21).
  #   - A Cilium annotation must be on the allowlist: the others change
  #     what the guards mean (`src-ranges-policy: deny` inverts the
  #     ranges) (DP-K4).
  # Pods and namespaces (`clan-cilium-annotations`): no Cilium annotation
  # but the pod pool choice. Two of them switch Cilium's source check
  # off, and then a pod forges any source (DP-S4).
  # Status writes (`clan-status-annotations`): an update of `pods/status`,
  # `services/status` or `namespaces/status` stores metadata too (probe
  # F d). It may not add or change a Cilium annotation off the
  # allowlist, nor a Service's `clan.lol/pool`. Only a change is judged:
  # a kubelet's status write of a pod touches neither and passes.
  # Pods (`clan-host-ports-pods`): no `hostPort` (DP-K3, DP-K6). Cilium
  # serves it in eBPF on every node address, with no source range and
  # ahead of the firewall matrix. In every namespace, `kube-system`
  # included. A pod on the host's network is exempt: its ports are host
  # sockets behind the firewall, and the API server mirrors each
  # containerPort into hostPort there (the Cilium agent, envoy and
  # operator carry them).
  # rke2 (`clan-no-helm-charts`): its helm controller cannot be switched
  # off; no `helm.cattle.io` object is admitted (DP-K15). One update
  # passes: of an object being deleted, so its finalizer can go (run W
  # W1).
  # Every policy renders always (DP-K12): no option switches one off.
  # Ranges judge sources outside the cluster only: a member or a pod is
  # translated at connect() and never judged.
  # JSONPatch, not ApplyConfiguration: the ranges are an atomic list,
  # which an apply configuration may not set (probe O3).
  serviceSourcesName = "clan-service-sources";
  serviceLocalName = "clan-service-local";
  annotationsName = "clan-cilium-annotations";
  noHelmName = "clan-no-helm-charts";
  statusName = "clan-status-annotations";
  # The fields the mutating policies own. The DP-K13 re-judge reports a
  # Service whose dry-run update changes one: today's rules would not
  # admit it as it is, and the mutation hides that from the validating
  # rules.
  # The guard copy in the cluster (item 3, DP-K10): one ConfigMap,
  # written by the clusterInit server's apply, read by every server's
  # guards unit. A ConfigMap holds at most 1 MiB; the copy stays far
  # below (an eval assertion keeps it under half of that).
  guardCopy = {
    name = "clan-guards";
    namespace = "kube-system";
    key = "guards.json";
    # R23, DP-K30: Cilium's Nix-owned objects as the writer applied them
    ciliumKey = "cilium.json";
    maxBytes = 512 * 1024;
    kinds = [
      "ValidatingAdmissionPolicy"
      "ValidatingAdmissionPolicyBinding"
      "MutatingAdmissionPolicy"
      "MutatingAdmissionPolicyBinding"
    ];
  };
  # R23, DP-K30: what the drift report compares. The keys of
  # `cilium-config` a hand edit could turn against the data plane or the
  # guards (only those the bundle sets are copied), and every object of
  # these kinds (cluster-scoped Cilium resources).
  ciliumDrift = {
    configKeys = [
      "bpf-lb-acceleration"
      "bpf-lb-external-clusterip"
      "bpf-lb-sock"
      "bpf-lb-source-range-all-types"
      "default-lb-service-ipam"
      "devices"
      "enable-bgp-control-plane"
      "enable-bpf-masquerade"
      "enable-host-legacy-routing"
      "enable-ipsec"
      "enable-ipv4-masquerade"
      "enable-ipv6-masquerade"
      "enable-l7-proxy"
      "enable-lb-ipam"
      "enable-node-ipam"
      "enable-policy"
      "enable-wireguard"
      "hubble-disable-tls"
      "ipam"
      "ipv4-native-routing-cidr"
      "ipv6-native-routing-cidr"
      "kube-proxy-replacement"
      "mtu"
      "routing-mode"
      "static-cnp-path"
    ];
    kinds = [
      "CiliumBGPAdvertisement"
      "CiliumBGPClusterConfig"
      "CiliumBGPNodeConfigOverride"
      "CiliumBGPPeerConfig"
      "CiliumLoadBalancerIPPool"
      "CiliumPodIPPool"
    ];
  };
  mutatedFields = [
    "loadBalancerSourceRanges"
    "externalTrafficPolicy"
  ];
  serviceAnnotations = [
    "lbipam.cilium.io/ips"
    "lbipam.cilium.io/sharing-key"
    "service.cilium.io/global"
    "service.cilium.io/shared"
    "service.cilium.io/affinity"
    "service.cilium.io/global-sync-endpoint-slices"
  ];
  podAnnotations = [
    "ipam.cilium.io/ip-pool"
    "ipam.cilium.io/ipv4-pool"
    "ipam.cilium.io/ipv6-pool"
  ];
  mkAdmissionResources = {
    manifestLabels,
    # CIDRs, both families: { defaults; allowed; }, and with a private
    # pool (D302) { private = { pool; ranges; }; }
    sources,
    # the LB-IPAM pools: name -> { blocks; public; }
    pools ? {},
    # rke2: refuse `helm.cattle.io` objects
    refuseHelmCharts ? false,
    # DP-K24 (specs/host-services.md §7.1): the ports host services own
    # on the nodes, TCP or UDP. A Service or a pod that claimed one
    # would take every packet from the host socket, silently; the port
    # is refused in both protocols.
    hostPorts ? [],
    # B8: the ClusterMesh API server's internal VIP; only its own Service
    # may request it, so no Service squats it while that one is recreated
    meshVip ? null,
  }: let
    portList = "[${lib.concatMapStringsSep ", " toString hostPorts}]";
    celOf = values: "[${lib.concatMapStringsSep ", " (value: "'${value}'") values}]";
    # Upstream's own match for "a Cilium annotation", and the `io.cilium`
    # aliases (pkg/annotation/k8s.go)
    isCilium = key: "(${key}.matches('^([A-Za-z0-9-]+[.])*cilium[.]io/') || ${key}.startsWith('io.cilium'))";
    annotationsOf = "(has(object.metadata.annotations) ? object.metadata.annotations : {})";
    foreign = allowed: "${annotationsOf}.filter(k, ${isCilium "k"} && !(k in ${celOf allowed}))";
    rules = resources: [
      {
        apiGroups = [""];
        apiVersions = ["v1"];
        operations = [
          "CREATE"
          "UPDATE"
        ];
        inherit resources;
      }
    ];
    services = rules ["services"];
    # B8: a status write keeps metadata; it has no CREATE
    statusRules = [
      {
        apiGroups = [""];
        apiVersions = ["v1"];
        operations = ["UPDATE"];
        resources = [
          "pods/status"
          "services/status"
          "namespaces/status"
        ];
      }
    ];
    oldAnnotationsOf = "(has(oldObject.metadata.annotations) ? oldObject.metadata.annotations : {})";
    labelsOf = value: "(has(${value}.metadata.labels) && 'clan.lol/pool' in ${value}.metadata.labels ? ${value}.metadata.labels['clan.lol/pool'] : '')";
    isLb = "object.spec.type == 'LoadBalancer'";
    v1 = "admissionregistration.k8s.io";
    mutating = name: condition: patch: {
      MutatingAdmissionPolicy.${name} = {
        metadata.labels = manifestLabels;
        spec = {
          failurePolicy = "Fail";
          reinvocationPolicy = "Never";
          matchConstraints.resourceRules = services;
          matchConditions = [condition];
          mutations = [
            {
              patchType = "JSONPatch";
              jsonPatch.expression = patch;
            }
          ];
        };
      };
      MutatingAdmissionPolicyBinding.${name} = {
        metadata.labels = manifestLabels;
        spec.policyName = name;
      };
    };
    validating = name: resourceRules: variables: validations: {
      ValidatingAdmissionPolicy.${name} = {
        metadata.labels = manifestLabels;
        spec =
          {
            failurePolicy = "Fail";
            matchConstraints = {inherit resourceRules;};
            inherit validations;
          }
          // lib.optionalAttrs (variables != []) {inherit variables;};
      };
      ValidatingAdmissionPolicyBinding.${name} = {
        metadata.labels = manifestLabels;
        spec = {
          policyName = name;
          validationActions = ["Deny"];
        };
      };
    };
    publicPools = builtins.attrNames (lib.filterAttrs (_: pool: pool.public or false) pools);
    # D302: in the private pool a Service answers the tailnet
    private = sources.private or null;
    inPrivate = pool: "${pool} == '${private.pool}'";
    defaultRanges =
      if private == null
      then celOf sources.defaults
      else "(${inPrivate (labelsOf "object")} ? ${celOf private.ranges} : ${celOf sources.defaults})";
    allowedRanges =
      if private == null
      then celOf sources.allowed
      else "${celOf sources.allowed} + (${inPrivate (labelsOf "object")} ? ${celOf private.ranges} : [])";
    poolMap = "{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: pool: "'${name}': ${celOf pool.blocks}") pools)}}";
  in {
    ${v1}."v1" = lib.foldl' lib.recursiveUpdate {} (
      [
        (mutating serviceSourcesName {
            name = "load-balancer-without-ranges";
            expression = "${isLb} && (!has(object.spec.loadBalancerSourceRanges) || size(object.spec.loadBalancerSourceRanges) == 0)";
          }
          "[JSONPatch{op: 'add', path: '/spec/loadBalancerSourceRanges', value: ${defaultRanges}}]")
        (mutating serviceLocalName {
            name = "load-balancer-not-local";
            expression = "${isLb} && (!has(object.spec.externalTrafficPolicy) || object.spec.externalTrafficPolicy != 'Local')";
          }
          "[JSONPatch{op: 'add', path: '/spec/externalTrafficPolicy', value: 'Local'}]")
        (validating serviceSourcesName services [
            {
              name = "allowed";
              expression = allowedRanges;
            }
            {
              name = "ranges";
              expression = "has(object.spec.loadBalancerSourceRanges) ? object.spec.loadBalancerSourceRanges : []";
            }
            {
              name = "pool";
              expression = "has(object.metadata.labels) && 'clan.lol/pool' in object.metadata.labels ? object.metadata.labels['clan.lol/pool'] : ''";
            }
            {
              name = "pools";
              expression = poolMap;
            }
            {
              name = "requested";
              expression = "('lbipam.cilium.io/ips' in ${annotationsOf} ? ${annotationsOf}['lbipam.cilium.io/ips'].split(',').map(ip, ip.trim()) : []) + (has(object.spec.loadBalancerIP) && object.spec.loadBalancerIP != '' ? [object.spec.loadBalancerIP] : [])";
            }
            {
              name = "foreign";
              expression = foreign serviceAnnotations;
            }
          ] ([
              {
                expression = "object.spec.type != 'NodePort'";
                message = "type NodePort answers every source: use type LoadBalancer (its ports then answer loadBalancerSourceRanges only)";
              }
              {
                expression = "!has(object.spec.externalIPs) || size(object.spec.externalIPs) == 0";
                message = "externalIPs answer every source and are not allowed";
              }
              {
                expression = "!(${isLb}) || size(variables.ranges) > 0";
                message = "a LoadBalancer Service must set loadBalancerSourceRanges";
              }
              {
                expression = "!(${isLb}) || variables.pool in ${celOf publicPools} || variables.ranges.all(r, isCIDR(r) && variables.allowed.exists(a, cidr(a).containsCIDR(r)))";
                message = "every loadBalancerSourceRanges entry must lie inside the cluster's allowed sources (the members, the pods, the fabric's ranges and origins, the declared sources); only a Service in a public pool may take another range";
              }
              {
                expression = "!(${isLb}) || (has(object.spec.externalTrafficPolicy) && object.spec.externalTrafficPolicy == 'Local')";
                message = "a LoadBalancer Service must set externalTrafficPolicy: Local: a front never hides the sender";
              }
              {
                expression = "size(variables.requested) == 0 || (variables.pool in variables.pools && variables.requested.all(ip, isIP(ip) && variables.pools[variables.pool].exists(block, cidr(block).containsIP(ip))))";
                message = "a requested address must lie in the pool the Service names with the label clan.lol/pool";
              }
              {
                expression = "size(variables.foreign) == 0";
                messageExpression = "'Cilium annotations not on the allowlist: ' + variables.foreign.join(', ')";
              }
            ]
            ++ lib.optional (meshVip != null) {
              expression = "!('${meshVip}' in variables.requested) || (object.metadata.namespace == 'kube-system' && object.metadata.name == 'clustermesh-apiserver')";
              message = "${meshVip} is the ClusterMesh API server's address: only kube-system/clustermesh-apiserver may request it";
            }))
        (validating annotationsName (rules ["pods" "namespaces"]) [
            {
              name = "foreign";
              expression = foreign podAnnotations;
            }
          ] [
            {
              expression = "size(variables.foreign) == 0";
              messageExpression = "'Cilium annotations are not allowed on a pod or a namespace (they can switch source verification off): ' + variables.foreign.join(', ')";
            }
          ])
        (validating statusName statusRules [
            {
              name = "allowed";
              expression = "request.resource.resource == 'services' ? ${celOf serviceAnnotations} : ${celOf podAnnotations}";
            }
            {
              name = "changed";
              expression = "${annotationsOf}.filter(k, ${isCilium "k"} && !(k in variables.allowed) && (!(k in ${oldAnnotationsOf}) || ${oldAnnotationsOf}[k] != ${annotationsOf}[k]))";
            }
          ] [
            {
              expression = "size(variables.changed) == 0";
              messageExpression = "'a status write may not add or change a Cilium annotation off the allowlist: ' + variables.changed.join(', ')";
            }
            {
              expression = "request.resource.resource != 'services' || ${labelsOf "object"} == ${labelsOf "oldObject"}";
              message = "a status write may not change the label clan.lol/pool";
            }
          ])
        (validating "clan-host-ports-pods" (rules ["pods"]) [
            {
              name = "containers";
              expression = "object.spec.containers + (has(object.spec.initContainers) ? object.spec.initContainers : [])";
            }
          ] ([
              {
                expression = "(has(object.spec.hostNetwork) && object.spec.hostNetwork) || variables.containers.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort)))";
                message = "a hostPort answers every source on every node address, ahead of the firewall: use a LoadBalancer Service (its ports answer loadBalancerSourceRanges only)";
              }
            ]
            ++ lib.optional (hostPorts != []) {
              expression = "variables.containers.all(c, !has(c.ports) || c.ports.all(p, !has(p.hostPort) || !(p.hostPort in ${portList})))";
              message = "a hostPort of this pod is a port a host service owns on the nodes (${portList})";
            }))
      ]
      ++ lib.optionals (hostPorts != []) [
        (validating "clan-host-ports-services" services [] [
          {
            expression = "!has(object.spec.ports) || object.spec.ports.all(p, !has(p.nodePort) || !(p.nodePort in ${portList}))";
            message = "a nodePort of this Service is a port a host service owns on the nodes (${portList}): the Service would take its packets";
          }
          {
            expression = "!(${isLb}) || !has(object.spec.ports) || object.spec.ports.all(p, !(p.port in ${portList}))";
            message = "a port of this LoadBalancer Service is a port a host service owns on the nodes (${portList})";
          }
        ])
      ]
      ++ lib.optional refuseHelmCharts (validating noHelmName [
          {
            apiGroups = ["helm.cattle.io"];
            apiVersions = ["*"];
            operations = [
              "CREATE"
              "UPDATE"
            ];
            resources = ["*"];
          }
        ] [] [
          {
            # an object being deleted may lose its finalizer (run W W1),
            # and nothing else: the controller runs the uninstall job
            # from the spec, so a spec change is refused (B7)
            expression = "request.operation == 'UPDATE' && has(oldObject.metadata.deletionTimestamp) && has(object.spec) == has(oldObject.spec) && (!has(object.spec) || object.spec == oldObject.spec)";
            message = "this cluster runs no chart through the distro's helm controller: render the objects with clan, or apply them with your GitOps tool";
          }
        ])
    );
  };

  # Render one CiliumLoadBalancerIPPool (D8: pool = address inventory +
  # serviceSelector only). The metadata.name defaults from the resource's
  # attribute key in the kubenix tree.
  mkPoolResource = {
    blocks,
    serviceSelector,
    manifestLabels,
  }: {
    spec = {
      blocks = map (cidr: {inherit cidr;}) blocks;
      serviceSelector.matchLabels = serviceSelector;
      # R38: the network address of a CIDR (an IPv6 block's subnet-router
      # anycast address) and its last address are never given out.
      # Cilium ignores it for a /32, /31, /128 or /127 (one address).
      allowFirstLastIPs = "No";
    };
    metadata.labels = manifestLabels;
  };

  # The default CiliumPodIPPool carrying the cluster's dual-stack pod CIDRs.
  mkPodIPPoolResource = {
    clusterCidr,
    manifestLabels,
  }: let
    cidrs = lib.splitString "," clusterCidr;
  in {
    spec = {
      ipv4 = {
        cidrs = [(builtins.elemAt cidrs 0)];
        maskSize = (import ./pod-mask.nix).ipv4;
      };
      ipv6 = {
        cidrs = [(builtins.elemAt cidrs 1)];
        maskSize = (import ./pod-mask.nix).ipv6;
      };
    };
    metadata.labels = manifestLabels;
  };

  # Helper for every clan-rendered external-facing Service (invariants
  # 5/6): ETP Local. Explicit pools use the BGP class for LB-IPAM
  # allocation; advertisement remains selector-driven.
  mkLBService = {
    name,
    namespace ? "default",
    manifestLabels,
    labels ? {},
    annotations ? {},
    loadBalancerClass ? "io.cilium/bgp-control-plane",
    ports,
    selector ? null,
    extraSpec ? {},
  }: {
    apiVersion = "v1";
    kind = "Service";
    metadata =
      {
        inherit name namespace;
        labels = manifestLabels // labels;
      }
      // lib.optionalAttrs (annotations != {}) {inherit annotations;};
    spec =
      {
        type = "LoadBalancer";
        externalTrafficPolicy = "Local";
        inherit ports;
      }
      // lib.optionalAttrs (loadBalancerClass != null) {inherit loadBalancerClass;}
      // lib.optionalAttrs (selector != null) {inherit selector;}
      // extraSpec;
  };

  # The uniform clan-rendered CoreDNS for cluster.local (D46) — typed
  # resources, no chart. The distro's own CoreDNS is always off
  # (DP-K15), so there is one claimant of the clusterDNS Service IP. The
  # coredns.rewrites (D21/D22 aliasing) fold into the Corefile, so k3s and
  # rke2 behave identically.
  mkCoreDNSResources = {
    clusterDNS,
    image,
    rewrites,
    manifestLabels,
    # D70: the number of machines in the cluster (servers and agents).
    memberCount ? 1,
  }: {
    "core"."v1".ServiceAccount."coredns" = {
      metadata = {
        namespace = "kube-system";
        labels = manifestLabels;
      };
    };

    "rbac.authorization.k8s.io"."v1".ClusterRole."coredns" = {
      metadata.labels = manifestLabels;
      rules = [
        {
          apiGroups = [""];
          resources = [
            "endpoints"
            "services"
            "pods"
            "namespaces"
          ];
          verbs = [
            "list"
            "watch"
          ];
        }
        {
          apiGroups = ["discovery.k8s.io"];
          resources = ["endpointslices"];
          verbs = [
            "list"
            "watch"
          ];
        }
      ];
    };

    "rbac.authorization.k8s.io"."v1".ClusterRoleBinding."coredns" = {
      metadata.labels = manifestLabels;
      roleRef = {
        apiGroup = "rbac.authorization.k8s.io";
        kind = "ClusterRole";
        name = "coredns";
      };
      subjects = [
        {
          kind = "ServiceAccount";
          name = "coredns";
          namespace = "kube-system";
        }
      ];
    };

    "core"."v1".ConfigMap."coredns" = {
      metadata = {
        namespace = "kube-system";
        labels = manifestLabels;
      };
      data.Corefile = lib.concatStringsSep "\n" (
        [
          ".:53 {"
          "    errors"
          "    health {"
          "        lameduck 10s"
          "    }"
          "    ready"
        ]
        ++ map (r: "    rewrite ${r}") rewrites
        ++ [
          "    kubernetes cluster.local in-addr.arpa ip6.arpa {"
          "        pods insecure"
          "        fallthrough in-addr.arpa ip6.arpa"
          "        ttl 30"
          "    }"
          "    forward . /etc/resolv.conf"
          "    cache 30"
          "    loop"
          "    reload"
          "    loadbalance"
          "}"
          ""
        ]
      );
    };

    "apps"."v1".Deployment."coredns" = {
      metadata = {
        namespace = "kube-system";
        labels =
          manifestLabels
          // {
            "k8s-app" = "kube-dns";
          };
      };
      spec = {
        replicas = 2;
        strategy = {
          type = "RollingUpdate";
          rollingUpdate.maxUnavailable = 1;
        };
        selector.matchLabels."k8s-app" = "kube-dns";
        template = {
          metadata.labels =
            manifestLabels
            // {
              "k8s-app" = "kube-dns";
            };
          spec = {
            priorityClassName = "system-cluster-critical";
            serviceAccountName = "coredns";
            dnsPolicy = "Default";
            tolerations = [
              {
                key = "CriticalAddonsOnly";
                operator = "Exists";
              }
              {
                key = "node-role.kubernetes.io/control-plane";
                operator = "Exists";
                effect = "NoSchedule";
              }
            ];
            nodeSelector."kubernetes.io/os" = "linux";
            # D70: with two or more members the replicas never share a
            # node. The bundle applies before the second node is Ready;
            # `minDomains` keeps the second replica Pending until then,
            # so one dead node cannot take cluster DNS with it.
            topologySpreadConstraints = lib.optional (memberCount >= 2) {
              maxSkew = 1;
              minDomains = 2;
              topologyKey = "kubernetes.io/hostname";
              whenUnsatisfiable = "DoNotSchedule";
              labelSelector.matchLabels."k8s-app" = "kube-dns";
            };
            # Soft: a single-node cluster still schedules both.
            affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution = [
              {
                weight = 100;
                podAffinityTerm = {
                  labelSelector.matchLabels."k8s-app" = "kube-dns";
                  topologyKey = "kubernetes.io/hostname";
                };
              }
            ];
            containers.coredns = {
              inherit image;
              imagePullPolicy = "IfNotPresent";
              args = [
                "-conf"
                "/etc/coredns/Corefile"
              ];
              volumeMounts."config-volume" = {
                name = "config-volume";
                mountPath = "/etc/coredns";
                readOnly = true;
              };
              ports = {
                dns = {
                  name = "dns";
                  containerPort = 53;
                  protocol = "UDP";
                };
                dns-tcp = {
                  name = "dns-tcp";
                  containerPort = 53;
                  protocol = "TCP";
                };
              };
              resources = {
                limits.memory = "170Mi";
                requests = {
                  cpu = "100m";
                  memory = "70Mi";
                };
              };
              securityContext = {
                allowPrivilegeEscalation = false;
                capabilities = {
                  add = ["NET_BIND_SERVICE"];
                  drop = ["all"];
                };
                readOnlyRootFilesystem = true;
              };
              livenessProbe.httpGet = {
                path = "/health";
                port = 8080;
                scheme = "HTTP";
              };
              readinessProbe.httpGet = {
                path = "/ready";
                port = 8181;
                scheme = "HTTP";
              };
            };
            volumes."config-volume" = {
              name = "config-volume";
              configMap = {
                name = "coredns";
                items = [
                  {
                    key = "Corefile";
                    path = "Corefile";
                  }
                ];
              };
            };
          };
        };
      };
    };

    # The ClusterIP is pinned to the derived clusterDNS address, so the
    # distro's kubelet cluster-dns setting stays unchanged.
    "core"."v1".Service."kube-dns" = {
      metadata = {
        namespace = "kube-system";
        labels =
          manifestLabels
          // {
            "k8s-app" = "kube-dns";
          };
      };
      spec = {
        clusterIP = clusterDNS;
        selector."k8s-app" = "kube-dns";
        ports = {
          dns = {
            name = "dns";
            port = 53;
            protocol = "UDP";
          };
          dns-tcp = {
            name = "dns-tcp";
            port = 53;
            protocol = "TCP";
          };
        };
      };
    };
  };

  # The bundle itself. Returns:
  #   objects    — final object list (labels + config-hash applied; the
  #                clan.lol/config-hash LABEL carries only the first 32 hex
  #                chars — Kubernetes label values cap at 63 bytes)
  #   json       — builtins.toJSON objects (pure; for determinism tests)
  #   configHash — full sha256 over json
  #   path       — derivation with the multi-doc YAML (for environment.etc)
  mkBundle = {
    pkgs,
    # the kubenix flake input as a PATH (never touch .overlays/outputs —
    # evaluating the kubenix flake would drag its transitive inputs into
    # sandboxed test evals; lib/eval-modules.nix is the pure entry point)
    kubenixSrc,
    baseManifest,
    settings,
    instanceName,
    k8sServiceHost,
    k8sServicePort ? 6443,
    profile,
    pools,
    podIPCidr,
    clusterDNS,
    # digest-pinned CoreDNS image reference (repo:tag@digest) from the
    # artifact flake's pkgs/coredns/versions.nix
    coreDNSImage,
    manifestLabels,
    # D70: the number of machines in the cluster; CoreDNS spreads over
    # two nodes when there are two.
    memberCount ? 1,
    # { asns, hostAsns, members, sharedBgpPoolNames, nodeBgpPoolOwners }
    # — the D9 revised BGP v2 resource set, always
    # rendered (every cluster has its fabric pool, D83).
    bgp,
    # The resolved ClusterMesh facts (mesh.nix resolve, D60): placement,
    # exposure, replicas, VIPs, published endpoints, and peer configs.
    # Always non-null — every cluster runs the apiserver from first boot.
    mesh,
    # The guard policies (mkGuardPolicies): the same list every node
    # holds as files
    guardPolicies ? [],
    # specs/site.md §4.2: null on a fabric. { kind }: a cluster on a
    # site of that kind. The base manifest is then the `native`
    # profile's; no pod pool and no BGP object is rendered (Kubernetes'
    # allocator gives the pod blocks on a `lan` site, D170; no FRR runs
    # on a node, D134).
    native ? null,
    # D78: who may reach a Service front, { defaults; allowed; }: the
    # defaults are the pod CIDRs; the allowed set adds the members, the
    # fabric's leaves and origins, the mesh peers and
    # serviceSources.allowed. The admission policies render always.
    serviceSources,
    # DP-K21: the pools as admission sees them, label value ->
    # { blocks; public; }
    admissionPools ? {},
    # DP-K15: rke2 cannot switch its helm controller off
    refuseHelmCharts ? false,
    # DP-K24: the ports host services own on the nodes (both protocols)
    hostPorts ? [],
    # D97: render the metrics-only role for the user `clan-monitoring`
    metricsReader ? false,
    # D302: the nodes learn which private Services have a pod on them
    privateRoutes ? false,
    # DP-K25, DP-K8: the destinations toward which a pod keeps its own
    # address (the BPF ip-masq-agent's `nonMasqueradeCIDRs`): the native
    # ranges and the fabric's ranges, both families. Toward everything
    # else a pod leaves with its node's address. null renders no
    # ConfigMap: the agent then runs on its built-in list (every private
    # and documentation range).
    nonMasqueradeCIDRs ? null,
    # the ConfigMap the shipped manifest reads (org-pkgs lib.cilium)
    ipMasqConfigMap ? "ip-masq-agent",
    # DP-K22: the locks of the `floating-ip` instances whose candidates
    # are nodes of this cluster, [{ name; nodes; }]. Each is rendered
    # with the right of exactly those nodes to hold it.
    nodeLeases ? [],
    # B12: the admin kubeconfig's user (the shared vars file `user`);
    # null renders no binding (tests)
    adminUser ? null,
    # F7: the node directory the agents load the guard policy files from
    # (org-pkgs lib.cilium.staticPolicyPath)
    staticPolicyPath ? "/var/lib/clan-cnp",
    # Objects of another Nix-owned component (TopoLVM, D155), as plain
    # attrsets in apply order. They are no part of Cilium's manifest:
    # they pass neither the typed tree nor Cilium's validation, and are
    # hashed, labelled, applied and pruned with the rest.
    extraObjects ? [],
  }: let
    unsupported = unsupportedHelmValues settings.cilium.helmValues;

    # Helm-inflated TLS Secrets contain generated private keys. They are
    # never clan inputs: ClusterMesh material arrives at runtime through
    # clan vars, and endpoint-only peer Secrets are rendered separately.
    baseDocs = map (d: d // {obj = normalizeDoc d.obj;}) (
      builtins.filter (d: d.kind != "Secret") (
        map docResource (yaml.fromYAMLMulti (builtins.readFile baseManifest))
      )
    );

    baseResources =
      lib.foldl' (
        acc: r: lib.recursiveUpdate acc {${r.group}.${r.version}.${r.kind}.${r.name} = r.obj;}
      ) {}
      baseDocs;

    kubenixModule = {
      kubenix,
      lib,
      ...
    }: {
      imports = [kubenix.modules.k8s];
      kubernetes = {
        version = "1.36";
        # Our own labels are the contract (§6.11); the kubenix/hash
        # label is replaced by clan.lol/config-hash below.
        addHashLabel = false;

        # Replace kubenix's default annotations (project-name/k8s-version)
        # with the clan manifest labels on every object.
        api.defaults = lib.mkForce [
          {
            default = {
              metadata.labels = manifestLabels;
            };
          }
        ];

        customTypes = [
          {
            group = "cilium.io";
            version = "v2alpha1";
            kind = "CiliumPodIPPool";
            attrName = "ciliumPodIPPools";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumLoadBalancerIPPool";
            attrName = "ciliumLoadBalancerIPPools";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumBGPClusterConfig";
            attrName = "ciliumBGPClusterConfigs";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumBGPPeerConfig";
            attrName = "ciliumBGPPeerConfigs";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumBGPAdvertisement";
            attrName = "ciliumBGPAdvertisements";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumClusterwideNetworkPolicy";
            attrName = "ciliumClusterwideNetworkPolicies";
          }
          {
            group = "cilium.io";
            version = "v2";
            kind = "CiliumNetworkPolicy";
            attrName = "ciliumNetworkPolicies";
          }
        ];

        # The Cilium CRDs are created by the cilium operator at runtime
        # (the chart ships no crds/ dir), so the CRs must apply AFTER the
        # base objects; the bootstrap-apply oneshot retries until they
        # stick. kubenix orders CRDs/Namespaces first and everything else
        # in definition order otherwise — custom kinds land last via the
        # resourceOrder default fallback.
        resources = lib.mkMerge (
          [baseResources]
          ++ [
            (profilePatches {inherit profile k8sServiceHost k8sServicePort native;})
            # D96: the chart writes the cluster name into the Relay's own
            # config too. The Relay checks each agent's certificate for
            # `*.<cluster>.hubble-grpc.cilium.io`: with the chart's
            # `default` it refuses every agent and restarts forever.
            {
              "core"."v1".ConfigMap."hubble-relay-config".data."config.yaml" = lib.mkForce (
                relayConfig profile.cluster.name (lib.findFirst (d: d.obj.kind == "ConfigMap" && d.obj.metadata.name == "hubble-relay-config") (throw "kube-cluster/${instanceName}: the base manifest has no hubble-relay-config") baseDocs).obj.data."config.yaml"
              );
            }
            (meshLib.apiserverDeploymentPatch {inherit mesh;})
            (meshLib.apiserverServicePatch {inherit mesh;})
            (meshLib.peerSecrets {
              inherit manifestLabels;
              inherit (mesh) peerConfigs;
            })
            {
              # The chart omits this object when clustermesh.config is
              # disabled; the base manifest's apiserver mounts it. The
              # resolved peers each get an etcd user bound to the shared
              # read-only `remote` role (D60 route/identity bounds).
              "core"."v1".ConfigMap."clustermesh-remote-users" = {
                metadata = {
                  namespace = "kube-system";
                  labels = manifestLabels;
                };
                data."users.yaml" = meshLib.remoteUsersYaml mesh.peerConfigs;
              };
              ciliumLoadBalancerIPPools =
                lib.mapAttrs (
                  _name: pool:
                    mkPoolResource {
                      inherit manifestLabels;
                      inherit (pool) blocks serviceSelector;
                    }
                )
                pools;
            }
          ]
          # multi-pool IPAM only: with Kubernetes IPAM (a site) a node's
          # blocks are its Node's `spec.podCIDRs`
          ++ lib.optional (native == null) {
            ciliumPodIPPools.default = mkPodIPPoolResource {
              clusterCidr = podIPCidr;
              inherit manifestLabels;
            };
          }
          # D46: the uniform clan-rendered CoreDNS owns cluster.local; the
          # rewrites are folded into its Corefile.
          ++ [
            (mkCoreDNSResources {
              inherit clusterDNS manifestLabels memberCount;
              image = coreDNSImage;
              inherit (settings.coredns) rewrites;
            })
          ]
          ++ lib.optional (nonMasqueradeCIDRs != null) {
            "core"."v1".ConfigMap.${ipMasqConfigMap} = {
              metadata = {
                namespace = "kube-system";
                labels = manifestLabels;
              };
              data.config = builtins.toJSON {inherit nonMasqueradeCIDRs;};
            };
          }
          # DP-K22: the lock of a floating-ip instance, a ConfigMap whose
          # data holds a Lease's fields. A node's own identity may not
          # write a Lease outside `kube-node-lease` (the NodeRestriction
          # admission plugin refuses it whatever RBAC says); a ConfigMap
          # it may. It exists from the bundle (no data: the fields are
          # the decider's), so no node needs the right to create one; the
          # named nodes may read and update exactly this object.
          ++ map (lease: {
            "core"."v1".ConfigMap.${lease.name}.metadata = {
              namespace = "kube-system";
              labels = manifestLabels;
            };
            "rbac.authorization.k8s.io"."v1".Role.${lease.name} = {
              metadata = {
                namespace = "kube-system";
                labels = manifestLabels;
              };
              rules = [
                {
                  apiGroups = [""];
                  resources = ["configmaps"];
                  resourceNames = [lease.name];
                  verbs = ["get"];
                }
                {
                  apiGroups = [""];
                  resources = ["configmaps"];
                  resourceNames = [lease.name];
                  verbs = ["update"];
                }
              ];
            };
            "rbac.authorization.k8s.io"."v1".RoleBinding.${lease.name} = {
              metadata = {
                namespace = "kube-system";
                labels = manifestLabels;
              };
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "Role";
                inherit (lease) name;
              };
              subjects =
                map (node: {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "User";
                  name = "system:node:${node}";
                })
                lease.nodes;
            };
          })
          nodeLeases
          # B12: the admin kubeconfig's user is cluster-admin, by this
          # binding alone (no `system:masters`): a regenerated kubeconfig
          # moves the binding, so the old certificate is revoked
          ++ lib.optional (adminUser != null) {
            "rbac.authorization.k8s.io"."v1".ClusterRoleBinding."clan-cluster-admin" = {
              metadata.labels = manifestLabels;
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "ClusterRole";
                name = "cluster-admin";
              };
              subjects = [
                {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "User";
                  name = adminUser;
                }
              ];
            };
          }
          # D97 (tier B): the monitoring host's client certificate
          # (`CN=clan-monitoring`, from the cluster's client CA) reads
          # metrics only: the kubelet's `/metrics*` (nodes/metrics) and the
          # API server's `/metrics`. No pod, Secret or node object.
          ++ lib.optional privateRoutes {
            "rbac.authorization.k8s.io"."v1" = {
              ClusterRole."clan-private-routes" = {
                metadata.labels = manifestLabels;
                rules = [
                  {
                    apiGroups = [""];
                    resources = ["services"];
                    verbs = ["list"];
                  }
                  {
                    apiGroups = ["discovery.k8s.io"];
                    resources = ["endpointslices"];
                    verbs = ["list"];
                  }
                ];
              };
              ClusterRoleBinding."clan-private-routes" = {
                metadata.labels = manifestLabels;
                roleRef = {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "ClusterRole";
                  name = "clan-private-routes";
                };
                subjects = [
                  {
                    apiGroup = "rbac.authorization.k8s.io";
                    kind = "Group";
                    name = "system:nodes";
                  }
                ];
              };
            };
          }
          ++ lib.optional metricsReader {
            "rbac.authorization.k8s.io"."v1".ClusterRole."clan-metrics-reader" = {
              metadata.labels = manifestLabels;
              rules = [
                {
                  apiGroups = [""];
                  resources = ["nodes/metrics"];
                  verbs = ["get"];
                }
                {
                  nonResourceURLs = ["/metrics"];
                  verbs = ["get"];
                }
              ];
            };
            "rbac.authorization.k8s.io"."v1".ClusterRoleBinding."clan-metrics-reader" = {
              metadata.labels = manifestLabels;
              roleRef = {
                apiGroup = "rbac.authorization.k8s.io";
                kind = "ClusterRole";
                name = "clan-metrics-reader";
              };
              subjects = [
                {
                  apiGroup = "rbac.authorization.k8s.io";
                  kind = "User";
                  name = "clan-monitoring";
                }
              ];
            };
          }
          # D78, DP-K7, DP-K17: the guard policies, also as API objects
          ++ lib.optional (guardPolicies != []) {
            ciliumClusterwideNetworkPolicies = lib.listToAttrs (map (policy: lib.nameValuePair policy.name {inherit (policy) metadata spec;}) guardPolicies);
          }
          # D79, B8: who reaches the ClusterMesh API server. Its pods
          # carry `clan.lol/outside=allow` (a peer dials before the mesh
          # knows it); this policy keeps every port but etcd (2379) to the
          # local cluster. Under rke2's CIS profile it also lets the peers
          # past kube-system's default NetworkPolicy.
          ++ [
            {
              ciliumNetworkPolicies.${meshPolicyName} = mkMeshPolicyResource {inherit manifestLabels mesh;};
            }
          ]
          # D78: the admission policies (every Service front carries
          # source ranges; no hostPort; no foreign Cilium annotation)
          ++ [
            (mkAdmissionResources {
              inherit manifestLabels refuseHelmCharts hostPorts;
              sources = serviceSources;
              pools = admissionPools;
              meshVip = mesh.vip4 or null;
            })
          ]
          # D9: the BGP v2 resource set (the enable-bgp-control-plane
          # flag consistency is validated post-merge in validateBundle).
          # On a site no FRR runs on a node (D134), so there is nothing
          # to dial, but for the members that are edge backends: the
          # `edge` service runs their BGP instance, and Cilium announces
          # the public pools to it (specs/edge-ecmp.md §10).
          ++ lib.optional ((bgp.nodeAsn or null) != null) (bgpLib.mkSharedBgpResources {
            inherit instanceName manifestLabels;
            inherit (bgp) asns nodeAsn sharedBgpPoolNames;
          })
          ++ lib.optional ((bgp.nodeAsn or null) == null && (native == null || (bgp.members or []) != [])) (bgpLib.mkBgpResources ({inherit instanceName manifestLabels;} // bgp))
        );
      };
    };

    evalK8s = import "${kubenixSrc}/lib/eval-modules.nix" {inherit pkgs;};
    evaled = evalK8s {module = kubenixModule;};

    # Post-render object patching: list-valued leaves the kubenix typed
    # tree can only replace wholesale, which would go stale on chart
    # bumps. The --max-connected-clusters args of the apiserver and
    # kvstoremesh containers are patched list-surgically instead (D60
    # group uniformity), before validation and hashing.
    replaceArg = prefix: value: args:
      map (a:
        if lib.hasPrefix prefix a
        then "${prefix}${toString value}"
        else a)
      args;
    patchObject = o:
      if o.kind == "Deployment" && o.metadata.name == "clustermesh-apiserver"
      then
        o
        // {
          spec =
            o.spec
            // {
              template =
                o.spec.template
                // {
                  spec =
                    o.spec.template.spec
                    // {
                      containers =
                        map (
                          c:
                            if
                              lib.elem c.name [
                                "apiserver"
                                "kvstoremesh"
                              ]
                            then c // {args = replaceArg "--max-connected-clusters=" settings.mesh.maxConnectedClusters c.args;}
                            else c
                        )
                        o.spec.template.spec.containers;
                    };
                };
            };
        }
      else o;

    objects = map patchObject evaled.config.kubernetes.objects;

    baseObjects = map (d: d.obj) baseDocs;

    _validated = validateBundle {
      inherit
        instanceName
        profile
        mesh
        objects
        baseObjects
        staticPolicyPath
        native
        ;
    };

    allObjects = objects ++ extraObjects;

    withHash = let
      json = builtins.toJSON allObjects;
      configHash = builtins.hashString "sha256" json;
      # Kubernetes label values cap at 63 bytes — a full sha256 hex (64
      # chars) is rejected by the apiserver. A 128-bit prefix is plenty
      # for drift detection; the bundle's `configHash` output stays
      # full-length.
      configHashLabel = builtins.substring 0 32 configHash;
    in {
      inherit json configHash;
      objects =
        map (
          o:
            o
            // {
              metadata =
                o.metadata
                // {
                  labels =
                    (o.metadata.labels or {})
                    // {
                      "clan.lol/config-hash" = configHashLabel;
                    };
                };
            }
        )
        allObjects;
    };

    # Item 3 (owner 2026-12-05): the guard copy. The writer (the
    # clusterInit server) applies it with the bundle; every server's
    # guards unit restores absent guards from it, never from its own
    # generation (DP-K10). It holds the admission policies and their
    # bindings and the guard policies' API objects, labelled as applied.
    guardNames = map (policy: policy.name) guardPolicies;
    guardObjects = builtins.filter (o: lib.elem o.kind guardCopy.kinds || (o.kind == "CiliumClusterwideNetworkPolicy" && lib.elem o.metadata.name guardNames)) withHash.objects;
    guardsJson = builtins.toJSON {
      apiVersion = "v1";
      kind = "List";
      items = guardObjects;
    };
    # R23, DP-K30: Cilium's Nix-owned objects, for the drift report
    ciliumConfig = lib.findFirst (o: o.kind == "ConfigMap" && o.metadata.name == "cilium-config") {data = {};} withHash.objects;
    ciliumJson = builtins.toJSON {
      configHash = builtins.substring 0 32 withHash.configHash;
      config.data = lib.filterAttrs (key: _: lib.elem key ciliumDrift.configKeys) ciliumConfig.data;
      objects =
        map (o: {
          inherit (o) kind spec;
          inherit (o.metadata) name;
          resource = "${lib.toLower o.kind}s.cilium.io";
        })
        (builtins.filter (o: lib.elem o.kind ciliumDrift.kinds) withHash.objects);
    };
    guardsConfigMap = {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = {
        inherit (guardCopy) name namespace;
        labels =
          manifestLabels
          // {
            "clan.lol/config-hash" = builtins.substring 0 32 withHash.configHash;
          };
      };
      data = {
        ${guardCopy.key} = guardsJson;
        ${guardCopy.ciliumKey} = ciliumJson;
      };
    };
    final = withHash.objects ++ [guardsConfigMap];

    upstreamables = import "${kubenixSrc}/lib/upstreamables.nix" {inherit lib pkgs;};
  in
    assert unsupported
    == []
    || throw "kube-cluster/${instanceName}: cilium.helmValues keys have no layer-2 (ConfigMap/env) translation and would be silently dropped: ${
      lib.concatMapStringsSep ", " (lib.concatStringsSep ".") unsupported
    }";
    assert builtins.deepSeq _validated _validated;
    assert lib.stringLength guardsJson
    + lib.stringLength ciliumJson
    < guardCopy.maxBytes
    || throw "kube-cluster/${instanceName}: the guard copy is ${toString (lib.stringLength guardsJson + lib.stringLength ciliumJson)} bytes; a ConfigMap holds at most 1 MiB"; {
      inherit (withHash) configHash;
      objects = final;
      json = builtins.toJSON final;
      path = upstreamables.toMultiDocumentYaml "clan-bootstrap-${instanceName}.yaml" final;
      # the guard copy as stored (eval tests; its size)
      guards = {
        objects = guardObjects;
        bytes = lib.stringLength guardsJson + lib.stringLength ciliumJson;
        cilium = builtins.fromJSON ciliumJson;
      };
    };
}
