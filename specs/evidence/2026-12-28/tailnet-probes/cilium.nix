# What the Cilium probes share: k3s with Cilium 1.20.5, offline, in one of
# three modes, and a test Service. `native` uses kubernetes IPAM and pod
# ranges as subnet routes; `vxlan` and `geneve` use multi-pool IPAM.
{
  pkgs,
  org,
  mtu,
  mode,
  who,
  overhead ? 24,
  extraValues ? {},
  extraObjects ? [],
  serviceLabels ? {},
}: let
  inherit (pkgs) lib;
  native = mode == "native";
  image = {
    useDigest = false;
    pullPolicy = "IfNotPresent";
  };
  values =
    {
      inherit image;
      envoy = {inherit image;};
      operator = {
        inherit image;
        replicas = 1;
      };
      k8sServiceHost = "API_ADDRESS";
      k8sServicePort = 6443;
      kubeProxyReplacement = true;
      ipv6.enabled = true;
      routingMode =
        if native
        then "native"
        else "tunnel";
      ipam =
        if native
        then {mode = "kubernetes";}
        else {
          mode = "multi-pool";
          operator.autoCreateCiliumPodIPPools.default = {
            ipv4 = {
              cidrs = ["10.42.0.0/16"];
              maskSize = 26;
            };
            ipv6 = {
              cidrs = ["fd42::/104"];
              maskSize = 120;
            };
          };
        };
      devices = "eth1 tailscale0 g+ t0 te+";
      # native: pods must fit the GRE tunnel too, and nothing takes the 24
      # bytes off for them (tunnel mode takes 50, which is enough)
      MTU =
        if native
        then mtu - overhead
        else mtu;
      bpf.masquerade = true;
      enableIPv4Masquerade = true;
      enableIPv6Masquerade = true;
      ipv4NativeRoutingCIDR = "10.42.0.0/16";
      ipv6NativeRoutingCIDR = "fd42::/56";
    }
    // lib.optionalAttrs (!native) {tunnelProtocol = mode;}
    // extraValues;
  chart = pkgs.fetchurl {
    url = "https://helm.cilium.io/cilium-1.20.5.tgz";
    hash = "sha256-DHWS63UXns9G3T7CIUWRbwFkxEASFOoVr7WyMLHRGiE=";
  };
in {
  inherit native;
  images =
    [
      pkgs.k3s.airgap-images-amd64-tar-zst
      (pkgs.dockerTools.buildImage {
        name = "who";
        tag = "1";
        copyToRoot = [pkgs.curl];
        config.Entrypoint = ["${who}"];
      })
    ]
    ++ map (name: org.packages.x86_64-linux.${name}) (org.lib.cilium.release "1.20.5").imagePackageNames;
  manifest = pkgs.runCommand "cilium.yaml" {nativeBuildInputs = [pkgs.kubernetes-helm];} ''
    helm template cilium ${chart} --namespace kube-system --kube-version 1.36.0 -f ${pkgs.writeText "values.json" (builtins.toJSON values)} > $out
  '';
  objects = pkgs.writeText "objects.yaml" (lib.concatMapStringsSep "\n---\n" builtins.toJSON ([
      {
        apiVersion = "cilium.io/v2";
        kind = "CiliumLoadBalancerIPPool";
        metadata.name = "public";
        spec.blocks = [{cidr = "203.0.113.10/32";} {cidr = "2001:db8:f::10/128";}];
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "who";
          labels = serviceLabels;
        };
        spec = {
          type = "LoadBalancer";
          externalTrafficPolicy = "Local";
          ipFamilyPolicy = "RequireDualStack";
          ipFamilies = ["IPv4" "IPv6"];
          selector.app = "who";
          ports = [{port = 80;}];
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "DaemonSet";
        metadata.name = "who";
        spec = {
          selector.matchLabels.app = "who";
          template = {
            metadata.labels.app = "who";
            spec.containers = [
              {
                name = "who";
                image = "who:1";
                imagePullPolicy = "Never";
                env = [
                  {
                    name = "NODE";
                    valueFrom.fieldRef.fieldPath = "spec.nodeName";
                  }
                ];
              }
            ];
          };
        };
      }
    ]
    ++ extraObjects));
}
