{
  config,
  lib,
  ...
}: let
  t = lib.types;
  schema = readOnly: let
    fact = type: default: description:
      lib.mkOption {
        inherit
          type
          default
          description
          readOnly
          ;
      };
    str = fact t.str "";
    strList = fact (t.listOf t.str) [];
    nullableStr = fact (t.nullOr t.str) null;
    nullableInt = fact (t.nullOr t.int) null;
    bool = fact t.bool false;
  in {
    schemaVersion = fact t.ints.positive 1 "Network facts schema version.";
    forwarding = bool "Whether any declared service enables host packet forwarding.";
    fabricInside = strList "Links, beside the tailnet's, whose hosts may reach a cluster's pod and Service addresses through this machine (the kube guard `inet kube-<instance>` reads it). Set by the service that owns the link: a router zone only with `fabric = true`.";
    node = {
      name = str "Clan machine identity.";
    };
    clusters = lib.mkOption {
      type = t.attrsOf (
        t.submodule {
          options = {
            distro = str "k3s or rke2.";
            ciliumId = nullableInt "Resolved Cilium cluster identity.";
            podCIDRv4 = nullableStr "Declared IPv4 pod CIDR.";
            podCIDRv6 = nullableStr "Declared IPv6 pod CIDR.";
            serviceCIDRv4 = nullableStr "Declared IPv4 Service CIDR.";
            serviceCIDRv6 = nullableStr "Declared IPv6 Service CIDR.";
          };
        }
      );
      default = {};
      inherit readOnly;
      description = "Declared Kubernetes cluster and native datapath facts.";
    };
  };
in {
  options.clan = {
    _networkFacts = schema false;
    networkFacts = lib.mkOption {
      type = t.submodule {options = schema false;};
      default = config.clan._networkFacts;
      readOnly = true;
      description = "Read-only, non-secret projection of declared build-time networking facts.";
    };
  };
}
