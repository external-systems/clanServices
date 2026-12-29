# The rke2 clan service: lib/kube-cluster/service.nix with what is rke2's
# own (K13, hard rule 4). Everything shared lives in lib/kube-cluster.
{inputs}: let
  # With its cloud controller off (DP-K16) the kubelet gets no `node-ip`
  # for a dual-stack node and picks one address of its own (k3s code,
  # which rke2 runs; `k3s-single` 2026-12-03). So the service passes
  # both node addresses itself, on servers and agents.
  # On a tailnet they are known at run time only: a drop-in names them
  # (lib/kube-cluster/tailnet.nix).
  nodeAddressFlag = ipv4: ipv6:
    if ipv4 == null
    then {kubelet-arg = [];}
    else {kubelet-arg = ["node-ip=${ipv4},${ipv6}"];};
in
  import ../../lib/kube-cluster/service.nix {
    inherit inputs;
    distro = {
      name = "rke2";
      displayName = "RKE2";
      readme = ./README.md;
      # rke2 joins through the supervisor (9345), behind its own LB front.
      supervisor = true;
      # `network.tailnet`: its addresses come from a drop-in at run time
      tailnet = true;
      serverUnit = "rke2-server.service";
      agentUnit = "rke2-agent.service";

      extraOptions = lib: {
        profile = lib.mkOption {
          type = lib.types.nullOr (lib.types.enum ["cis"]);
          default = null;
          example = "cis";
          description = ''
            The RKE2 hardening profile (D78). `"cis"` turns on the nixpkgs
            `services.rke2.cisHardening` option: the runtime runs with
            `--profile=cis`, etcd as its own user, the kernel parameters
            the kubelet then requires, and the profile's own default
            NetworkPolicies. The suite `rke2-join` (CIS profile) proves it. Cluster-level:
            every member must agree.
          '';
        };
      };
      # rke2 does not know `cluster-init`: a server without a `server:`
      # key founds the cluster.
      clusterInitKey = false;
      # rke2's helm controller cannot be switched off (DP-K15): every
      # packaged chart is disabled, and admission refuses a
      # `helm.cattle.io` object.
      refuseHelmCharts = true;

      imagesPackage = {
        package,
        arch,
      }:
        package."images-core-linux-${arch}-tar-zst";

      # Every packaged chart is off (DP-K15, owner P7). rke2 cannot
      # switch its helm controller off (it has no flag), so the controller
      # is left with nothing to act on: all twelve charts are disabled
      # (probe W 3) and an admission policy refuses `helm.cattle.io`
      # objects. Cilium and CoreDNS come from the bootstrap bundle;
      # ingress, snapshots, the Gateway API CRDs and the RuntimeClasses
      # are day-2.
      disabledAddons = [
        "rke2-cilium"
        "rke2-coredns"
        "rke2-ingress-nginx"
        "rke2-metrics-server"
        "rke2-snapshot-controller"
        "rke2-snapshot-controller-crd"
        "rke2-snapshot-validation-webhook"
        "rke2-gateway-api-crd"
        "rke2-runtimeclasses"
        "rke2-security-responder"
        "rke2-traefik"
        "rke2-traefik-crd"
      ];

      serverConfig = {
        resolvedCidrs,
        podSecurityFile,
        audit,
        nodeIPv4,
        nodeIPv6,
        ...
      }:
        {
          cluster-dns = resolvedCidrs.clusterDNS;
          # DP-K16: no cloud controller. rke2 runs its own CCM as a static
          # pod by default, and its kubelets then carry
          # `--cloud-provider=external` and wait for it (probe 2026-12-05).
          # Agents read the switch from the server's config. Cilium and FRR
          # own routes and LoadBalancers.
          disable-cloud-controller = true;
          inherit (nodeAddressFlag nodeIPv4 nodeIPv6) kubelet-arg;
          # D78: the Pod Security default; rke2 mounts the file into the
          # API server's static pod. rke2 writes and rotates the audit log
          # itself (server/logs/audit.log); the service gives the policy.
          pod-security-admission-config-file = podSecurityFile;
          # BYO CNI: canonical Cilium comes from the bootstrap bundle,
          # not the bundled rke2-cilium chart (§6.4).
          cni = "none";
        }
        // {ingress-controller = "none";}
        // (
          if audit != {}
          then {audit-policy-file = audit.policyFile;}
          else {}
        );

      agentConfig = {
        nodeIPv4,
        nodeIPv6,
        ...
      }: {
        inherit (nodeAddressFlag nodeIPv4 nodeIPv6) kubelet-arg;
      };

      # rke2 syncs the CA tree on every server, so each one has the var.
      pkiGeneratorOn = "server";

      nixos = {
        lib,
        role,
        isServer,
        isInit,
        settings,
        joinUrl,
        serverTokenPath,
        agentTokenPath,
        nodeIPv4,
        nodeIPv6,
        computedNodeLabels,
        effectivePackage,
        effectiveImages,
        configPath,
        adminKubeconfigPath,
        ...
      }: {
        services.rke2 = {
          enable = true;
          # K-A1: `packages.rke2` is the runtime, not only the image
          # source; a mismatch asks for image tags the preloaded tarball
          # does not hold.
          package = effectivePackage;
          inherit role;
          serverAddr =
            if isInit
            then ""
            else joinUrl;
          tokenFile =
            if isServer
            then serverTokenPath
            else agentTokenPath;
          agentTokenFile = lib.mkIf isServer agentTokenPath;
          nodeIP =
            if nodeIPv4 == null
            then null
            else "${nodeIPv4},${nodeIPv6}";
          nodeLabel = computedNodeLabels;
          images = effectiveImages;
          cisHardening = settings.profile == "cis";
          # NO services.rke2.manifests: clan manifests are delivered
          # by the bootstrap bundle only (D40; §6.12 eval-rejects the
          # distro manifests dir for clan manifests — structurally
          # enforced by never writing there).
        };

        # Keep /etc/rancher/rke2 under NixOS's etc machinery so the
        # directory exists and is writable; rke2 writes its Pod
        # Security Admission config (rke2-pss.yaml) there at runtime.
        # rke2 reads /etc/rancher/rke2/config.yaml by default (the
        # nixpkgs module adds --config only when its configPath is
        # set), so the etc entry IS the config.
        environment.etc."rancher/rke2/config.yaml".source = configPath;

        # RKE2's runtime-image loader scans /var/lib/rancher/rke2/agent/images
        # for tarballs at the top level. The nixpkgs rke2 module links images
        # into a `nixos/` subdirectory, so we add top-level symlinks plus the
        # `.cache.json` marker that airgap imports expect.
        systemd.tmpfiles.rules =
          [
            "f /var/lib/rancher/rke2/agent/images/.cache.json 0600 root root -"
          ]
          # Admin kubeconfig (clan var) at the documented path.
          ++ lib.optionals isServer [
            "L+ /etc/rancher/rke2/admin-kubeconfig - - - - ${adminKubeconfigPath}"
          ]
          ++ map (
            img: "L+ /var/lib/rancher/rke2/agent/images/${builtins.unsafeDiscardStringContext (baseNameOf img)} - - - - ${toString img}"
          )
          effectiveImages;
      };

      # PKI sync (servers only): the pre-generated kube-pki CA tree
      # lands in rke2's tls dir BEFORE rke2-server starts, so rke2 adopts
      # the custom CAs instead of generating its own.
      pki = {
        lib,
        kube,
        pkgs,
        instanceName,
        isServer,
        pkiGenerator,
        ...
      }:
        lib.mkIf isServer (
          kube.nixos.mkPkiSync {
            inherit pkgs pkiGenerator;
            tlsDir = "/var/lib/rancher/rke2/server/tls";
            beforeUnit = "rke2-server.service";
            namePrefix = "rke2-${instanceName}";
          }
        );
    };
  }
