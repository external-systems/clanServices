# The k3s clan service: lib/kube-cluster/service.nix with what is k3s's
# own (K13, hard rule 4). Everything shared lives in lib/kube-cluster.
{inputs}: let
  # With its cloud controller off (DP-K16) k3s passes the kubelet no
  # `node-ip` for a dual-stack node, and the kubelet then picks one
  # address of its own: the underlay's, IPv4 only (`k3s-single`,
  # 2026-12-03). So the service passes both node addresses itself.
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
      name = "k3s";
      displayName = "k3s";
      readme = ./README.md;
      # k3s serves joins on the API port: no separate supervisor front.
      supervisor = false;
      # `network.tailnet`: its addresses come from a drop-in at run time
      tailnet = true;
      serverUnit = "k3s.service";
      agentUnit = "k3s.service";

      extraOptions = _: {};
      # k3s reads `cluster-init` in its config.yaml.
      clusterInitKey = true;

      imagesPackage = {
        package,
        arch,
      }:
        package."airgap-images-${arch}-tar-zst";

      # Every packaged add-on is off (DP-K15, owner P7): the bootstrap
      # bundle delivers CoreDNS and Cilium; ingress, storage, metrics, the
      # Gateway API CRDs and the RuntimeClasses are day-2. servicelb never
      # runs: Cilium LB-IPAM hands out LoadBalancer addresses (D42).
      disabledAddons = [
        "servicelb"
        "coredns"
        "traefik"
        "local-storage"
        "metrics-server"
        "gateway-api-crd"
        "runtimes"
      ];

      serverConfig = {
        nodeIPv4,
        nodeIPv6,
        kubeapiPort,
        podSecurityFile,
        audit,
        ...
      }: {
        https-listen-port = kubeapiPort;
        # D78: the Pod Security default, and the audit log (rotated)
        kube-apiserver-arg =
          ["admission-control-config-file=${podSecurityFile}"]
          ++ (
            if audit != {}
            then [
              "audit-policy-file=${audit.policyFile}"
              "audit-log-path=${audit.logPath}"
              "audit-log-maxage=30"
              "audit-log-maxbackup=10"
              "audit-log-maxsize=100"
            ]
            else []
          );
        flannel-backend = "none";
        disable-network-policy = true;
        # DP-K15: no helm-controller (the bootstrap bundle delivers), and
        # no embedded cloud controller (DP-K16: Cilium and FRR own routes
        # and LoadBalancers). No `disable-apiserver-lb` here: a k3s server
        # does not know the key (it is an agent's).
        disable-helm-controller = true;
        disable-cloud-controller = true;
        inherit (nodeAddressFlag nodeIPv4 nodeIPv6) kubelet-arg;
        # K9: Secrets encrypted at rest in etcd, as rke2 does by default
        secrets-encryption = true;
      };

      agentConfig = {
        nodeIPv4,
        nodeIPv6,
        ...
      }: {
        disable-apiserver-lb = true;
        inherit (nodeAddressFlag nodeIPv4 nodeIPv6) kubelet-arg;
      };

      # specs/topolvm.md: TopoLVM is built and proven on k3s. The
      # scheduler runs inside the k3s server process, on the host: it
      # reads a configuration file at any path, and this is the
      # kubeconfig k3s gives it. k3s ships no snapshot controller.
      topolvm = {
        schedulerKubeconfig = "/var/lib/rancher/k3s/server/cred/scheduler.kubeconfig";
        snapshotController = true;
      };

      # k3s seeds the CA tree once, on the init server.
      pkiGeneratorOn = "init";

      nixos = {
        lib,
        role,
        isServer,
        isInit,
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
        services.k3s = {
          enable = true;
          package = effectivePackage;
          inherit role;
          # Never the module's `clusterInit`: it renders the command-line
          # flag `--cluster-init`, and a flag beats `config.yaml.d`. The
          # rendered config.yaml carries `cluster-init: true` on the init
          # server, which the decider's rejoin drop-in turns off (D78,
          # probe P4).
          clusterInit = false;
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
          # NO services.k3s.manifests / services.k3s.charts: clan
          # manifests are delivered by the bootstrap bundle only (D40;
          # §6.12 eval-rejects the distro manifests dir for clan
          # manifests — structurally enforced by never writing there).
        };

        environment.etc."rancher/k3s/config.yaml".source = configPath;

        systemd.tmpfiles.rules = lib.optionals isServer [
          "L+ /etc/rancher/k3s/admin-kubeconfig - - - - ${adminKubeconfigPath}"
        ];
      };

      # The init server seeds the custom CA tree into k3s's tls dir
      # before k3s first starts; joining servers get it from the
      # cluster.
      pki = {
        lib,
        pkgs,
        instanceName,
        isInit,
        pkiGenerator,
        ...
      }:
        lib.mkIf isInit {
          systemd.services."k3s-${instanceName}-pki-seed" = {
            description = "Seed the initial k3s custom CA certificates";
            wantedBy = ["multi-user.target"];
            before = ["k3s.service"];
            requiredBy = ["k3s.service"];
            # an assertion, not a condition: see lib/kube-cluster/nixos.nix
            unitConfig.AssertPathExists =
              pkiGenerator.files."server-ca.key".path;
            serviceConfig = {
              Type = "oneshot";
              User = "root";
              ExecStart = pkgs.writeShellScript "k3s-${instanceName}-pki-seed" ''
                set -euo pipefail
                TLS_DIR=/var/lib/rancher/k3s/server/tls
                if [ -e "$TLS_DIR/service.current.key" ] || [ -e "$TLS_DIR/server-ca.nochain.crt" ]; then
                  exit 0
                fi
                mkdir -p "$TLS_DIR/etcd"
                chmod 700 "$TLS_DIR" "$TLS_DIR/etcd"
                ${pkgs.coreutils}/bin/install -Dm644 ${
                  pkiGenerator.files."server-ca.crt".path
                } "$TLS_DIR/server-ca.crt"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."server-ca.key".path
                } "$TLS_DIR/server-ca.key"
                ${pkgs.coreutils}/bin/install -Dm644 ${
                  pkiGenerator.files."client-ca.crt".path
                } "$TLS_DIR/client-ca.crt"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."client-ca.key".path
                } "$TLS_DIR/client-ca.key"
                ${pkgs.coreutils}/bin/install -Dm644 ${
                  pkiGenerator.files."request-header-ca.crt".path
                } "$TLS_DIR/request-header-ca.crt"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."request-header-ca.key".path
                } "$TLS_DIR/request-header-ca.key"
                ${pkgs.coreutils}/bin/install -Dm644 ${
                  pkiGenerator.files."etcd-peer-ca.crt".path
                } "$TLS_DIR/etcd/peer-ca.crt"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."etcd-peer-ca.key".path
                } "$TLS_DIR/etcd/peer-ca.key"
                ${pkgs.coreutils}/bin/install -Dm644 ${
                  pkiGenerator.files."etcd-server-ca.crt".path
                } "$TLS_DIR/etcd/server-ca.crt"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."etcd-server-ca.key".path
                } "$TLS_DIR/etcd/server-ca.key"
                ${pkgs.coreutils}/bin/install -Dm600 ${
                  pkiGenerator.files."service.key".path
                } "$TLS_DIR/service.key"
              '';
            };
          };
        };
    };
  }
