{lib, ...}: let
  # K-A7: addresses and prefixes are typed; a typo fails at evaluation,
  # not in a firewall set, HAProxy or a kubeconfig
  ip = import ../ip.nix {inherit lib;};
in {
  options = {
    domain = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[a-z0-9]([-a-z0-9.]*[a-z0-9])?");
      default = null;
      example = "example.org";
      description = ''
        Domain name for the cluster (lower-case letters, digits, `-` and
        `.`). null lets the distro service fall back to clan meta.domain.
      '';
    };

    network = {
      fabric = lib.mkOption {
        type = lib.types.submodule {
          options = {
            service = lib.mkOption {
              type = lib.types.str;
              description = ''
                Name of the clanService that exports the generic
                node_transport interface (the transport source — e.g.
                routed-fabric, or any third-party native router
                implementing the neutral schemaVersion 2 seam, D58,
                D72). The cluster consumes that instance's node_transport
                export ONLY; it never branches on provider service names.
              '';
            };
            instance = lib.mkOption {
              type = lib.types.str;
              description = "Name of the transport instance to consume.";
            };
          };
        };
        example = {
          service = "routed-fabric";
          instance = "fabric";
        };
        description = ''
          Required. The transport source consumed through the generic
          node_transport schemaVersion 2 export (D58): every member's
          node addresses, links and MTU come from it. routed-fabric is
          the only transport (D72); a one-machine cluster is a
          one-machine fabric (SPEC.md D76). The mesh group defaults to
          the transport instance name (D54).
        '';
      };
      podCIDRv4 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv4Cidr;
        default = null;
        description = ''
          IPv4 pod CIDR. null derives from cilium.id:
          10.<2id-1>.0.0/16.
        '';
      };
      podCIDRv6 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6Cidr;
        default = null;
        description = ''
          IPv6 pod CIDR. null derives from cilium.id:
          fd10:<2id-1>::/56.
        '';
      };
      serviceCIDRv4 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv4Cidr;
        default = null;
        description = ''
          IPv4 service CIDR. null derives from cilium.id:
          10.<2id>.0.0/16.
        '';
      };
      serviceCIDRv6 = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6Cidr;
        default = null;
        description = ''
          IPv6 service CIDR. null derives from cilium.id:
          fd10:<2id>::/112.
        '';
      };
    };

    cilium = {
      id = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 255);
        default = null;
        description = ''
          Cilium cluster id (1-255, unique per cluster, eval-asserted).
          null (default) resolves to a stable hash of the instance name
          mapped into 1-127. An explicit id above 127 requires explicit
          network.podCIDRv4 + network.serviceCIDRv4 (the derived
          10.<2id-1>/10.<2id> space overflows the /8 past 127).
          Drives the pod/service CIDR derivation, clusterDNS, and the
          HAProxy ports (7442+id, +1000).

          Migration: deployments predating the hashed default must pin
          their current id (and v4 CIDRs when > 127) before upgrading.
        '';
      };
      helmValues = lib.mkOption {
        type = lib.types.attrs;
        default = {};
        description = ''
          Admin override hatch for the canonical Cilium profile (§6.4).
          Merged post-profile and translated into bundle patches
          (cilium-config ConfigMap data / KPR env); keys without a layer-2
          translation throw at eval. Post-merge invariants are validated
          and violations are eval errors.
        '';
      };
    };

    # LB-IPAM pools (D8): cluster-global, generic-named pools rendered into
    # the bootstrap bundle as CiliumLoadBalancerIPPool CRs. Per-machine
    # node-named pools (node-fate-bound) are auto-rendered for every member
    # from its join addresses + poolBlocks — they are NOT declared here.
    pools = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            blocks = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Address inventory: CIDR blocks served by this pool.";
            };
            serviceSelector = lib.mkOption {
              type = lib.types.attrsOf lib.types.str;
              description = ''
                matchLabels of the pool's serviceSelector. Every explicit
                pool draw pins io.cilium/bgp-control-plane; only BGP pools
                are selected for advertisement.
              '';
            };
            delivery = lib.mkOption {
              type = lib.types.enum [
                "node-fate-bound"
                "node-bgp"
                "floating"
                "shared-bgp"
                "external-class"
              ];
              description = ''
                How traffic reaches pool addresses + failure semantics
                (D8). node-fate-bound is per-machine scope and is rejected
                for declared (cluster-global) pools. node-bgp is the
                owner-only BGP delivery: exactly one `owner` machine
                advertises the pool's exact /32+/128 VIPs (no cross-node
                ECMP), requiring the BGP plane (bgp.enable — locked
                together, eval-asserted) and
                loadBalancerClass: io.cilium/bgp-control-plane on drawing
                Services (Cilium announces only that class or unset).
                shared-bgp likewise requires the BGP plane and the
                bgp-control-plane class; every healthy eligible node
                advertises (FRR/upstream ECMP, ETP-Local withdrawal).
                shared-bgp blocks must stay inside border-owned prefixes
                when a border is declared (fleet-wide check, D8 round 16).
              '';
            };
            owner = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                The machine that owns a node-bgp pool: only that node's
                Cilium advertises the pool's VIPs (D8 owner-only delivery).
                Required for node-bgp pools; null otherwise.
              '';
            };
            candidates = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [];
              description = ''
                Machine names a floating pool's runtime controller may move
                addresses to. floating ⇒ must cover the full candidate set
                (eval-asserted non-empty and subset of cluster members).
              '';
            };
          };
        }
      );
      default = {};
      description = ''
        Cluster-global CiliumLoadBalancerIPPool definitions (D8). Explicit
        pool draws pin io.cilium/bgp-control-plane; classless Services go
        to Node IPAM (D41).
      '';
    };

    # BGP v2 control plane (D9 revised). `enable` is locked to the presence
    # of node-bgp/shared-bgp pools (invariant 6, eval-asserted): BGP exists
    # only to deliver BGP pool VIPs (plus the always-on pod-pool
    # advertisements native routing requires, D49), and those pools cannot
    # work without it. With the default fabric (D10, fabric.enable = true)
    # a shared-bgp pool always exists, so the default here is consistent.
    bgp = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Render the BGP v2 resources (CiliumBGPClusterConfig per node,
          CiliumBGPPeerConfig, CiliumBGPAdvertisement). Must equal "any
          node-bgp or shared-bgp pool exists" — both directions are
          eval-asserted (§6.12).
        '';
      };
      advertiseClusterIPs = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          D13 opt-in: advertise Service ClusterIPs to BGP peers. Default
          off. Pod-pool advertisements are NOT optional: native routing
          requires FRR-distributed remote pod routes (D49), so the
          CiliumPodIPPool advertisement is always rendered.
        '';
      };
      ciliumASN = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 4294967295);
        default = null;
        description = ''
          The Cilium-side BGP ASN. null derives a deterministic private
          32-bit ASN from the instance name (D9). Pin only to escape a
          fleet-wide ASN collision (fleet-asserted).
        '';
      };
      hostASN = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 4294967295);
        default = null;
        description = ''
          The host-side BGP ASN Cilium peers with at `::1`. null derives
          the same deterministic node ASN as the native local-router
          producer. Set this explicitly when a third-party local-router
          implementation uses a different ASN.
        '';
      };
    };

    # The private fleet fabric (D10, round 17): one private shared-bgp
    # pool derived from the cluster's CIDR space, carrying the pinned
    # internal ClusterMesh apiserver IPv4 VIP at host offset 79 (D60).
    # Member-facing private DNS is wholly day-2 (D22 amended).
    fabric = {
      enable = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Render the private fleet fabric (D10): a cluster-global
          shared-bgp pool "<instance>-fabric" carrying the internal
          ClusterMesh apiserver IPv4 VIP (offset 79, D60). null defaults on
          for local-router transports (routed-fabric) and off for any
          other. Explicitly enabling it requires local-router BGP.
        '';
      };
      ipv4Block = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv4Cidr;
        default = null;
        description = ''
          Fabric pool IPv4 block. null derives 172.16.<ciliumId>.0/24.
          The prefix must be /25 or shorter (at least 128 addresses: the
          ClusterMesh apiserver VIP lives at offset 79, D10 round 17).
        '';
      };
      ipv6Block = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6Cidr;
        default = null;
        description = ''
          Fabric pool IPv6 block. null derives fd11:<ciliumId>::/64.
          Prefix must be /120 or shorter (the ClusterMesh apiserver VIP
          lives at offset 0x79).
        '';
      };
    };

    meshGroup = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        The mesh (trust-domain) group this cluster belongs to. null =
        the default group: the fabric instance name
        (network.fabric.instance). An explicit string names a group; clusters sharing a
        group form one trust domain (ClusterMesh, control domains — D43/
        D54). Same-group clusters must consume the same fabric instance
        (fleet-asserted). Recorded in the kube_cluster export.
      '';
    };

    # D60 normalized ClusterMesh settings (replaces the old flat meshPeers
    # knob — breaking, no migration shims).
    mesh = {
      # D54: full peering within one fabric instance is the default (null);
      # an explicit list names selective peers (symmetric, non-transitive;
      # fleet-asserted).
      peers = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Explicit ClusterMesh peers (cluster instance names) for selective
          peering (D54). null (default) = full peering among the clusters
          of the mesh group. Peering bounds the automatic cross-cluster
          pod/Service route policy rendered into fabric filters; selective
          peers must be symmetric and same-group (fleet-asserted).
        '';
      };

      placement = lib.mkOption {
        type = lib.types.enum [
          "voters"
          "workers"
          "all"
          "labels"
        ];
        default = "voters";
        description = ''
          clustermesh-apiserver placement (D60): voters (default — server
          nodes), workers (agent nodes), all, or labels (clan-declared/
          generated node labels only — a selector matching zero nodes is
          an eval error).
        '';
      };

      placementLabels = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {};
        description = ''
          Label selector for placement = labels. Only clan-declared
          (nodeLabels) or generated (role/machine/cluster/topology) labels
          are selectable; a selector matching zero cluster nodes is an
          eval error (D60).
        '';
      };

      exposure = lib.mkOption {
        type = lib.types.enum [
          "auto"
          "internal-load-balancer"
          "node-port"
          "external-load-balancer"
        ];
        default = "auto";
        description = ''
          clustermesh-apiserver exposure (D60): auto (default) picks
          internal-load-balancer when the transport exposes that
          capability, else node-port; unsupported or no-method selections
          are eval errors. external-load-balancer always wins on every
          overlay: it needs no internal capability, but requires an
          explicit non-clan loadBalancerClass and a dnsName (mesh.external).
          ETP Local on every method.
        '';
      };

      replicas = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 500);
        default = null;
        description = ''
          Independent clustermesh-apiserver replica count — internal and
          external LoadBalancer exposure ONLY. null (default) =
          min(3, eligible nodes); a user value must be positive and no
          larger than the eligible node count. FORBIDDEN on node-port
          exposure (replicas there equal the selected node count, D60).
        '';
      };

      nodePort = lib.mkOption {
        type = lib.types.ints.between 30000 32767;
        default = 32379;
        description = ''
          Node-port exposure port (Kubernetes NodePort range 30000–32767).
          Collision-checked per machine against every other mesh NodePort
          (D60).
        '';
      };

      maxConnectedClusters = lib.mkOption {
        type = lib.types.enum [
          255
          511
        ];
        default = 255;
        description = ''
          Cilium maxConnectedClusters (Cilium 1.20: 255 or 511). Set at
          install time; MUST be identical across every cluster of the mesh
          group (fleet-asserted, D60) — changing it live disrupts
          connectivity and policy enforcement.
        '';
      };

      external = {
        loadBalancerClass = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            External exposure ONLY: an explicit non-clan LoadBalancerClass
            (io.cilium/* classes are clan-internal and rejected). The
            class needs no internal transport capability — external
            exposure wins on every overlay (D60).
          '';
        };
        dnsName = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = null;
          description = ''
            External exposure ONLY: the DNS name peers dial and the
            certificate carries (DNS ONLY — a literal IP is rejected).
            DNS resolution is a runtime prerequisite (D60).
          '';
        };
        annotations = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = {};
          description = ''
            External exposure ONLY: provider Service annotations
            (external-dns is day-2 and never clan-rendered).
          '';
        };
      };
    };

    bootstrap = {
      apply = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Apply the kubenix bootstrap bundle on the clusterInit node via a
          systemd oneshot (kubectl apply --server-side
          --field-manager=clan-bootstrap, D40). false removes the unit —
          the day-2 off-ramp once GitOps has adopted the bundle.
        '';
      };
    };

    # Who reaches a pod from outside the cluster (SPEC.md D78,
    # specs/design-kube.md §3.4).
    outsideIngress = {
      policy = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Render the CiliumClusterwideNetworkPolicy `clan-outside-to-pods`:
          no pod takes a new connection from outside the cluster (Cilium's
          `world`: no member, no pod of this cluster, no ClusterMesh peer)
          unless the pod, or its namespace, carries the label
          `clan.lol/outside=allow`. It holds on every link, also where a
          Cilium device hands a packet to a local pod before netfilter
          sees it. Turn it off only when day-2 network policy owns the
          same guarantee.
        '';
      };
    };

    # Who reaches a Service front (a LoadBalancer address or a NodePort)
    # from outside the cluster (SPEC.md D78, specs/design-kube.md §3.5).
    nodePorts = {
      allowedSources = lib.mkOption {
        type = lib.types.listOf ip.types.cidr;
        default = [];
        example = [
          "192.0.2.0/24"
          "2001:db8::/48"
        ];
        description = ''
          Prefixes outside the cluster that may reach a Service front,
          beside the members, the pods and the fabric's origins (the
          networks of a router's zones with `fabric = true` on the
          cluster's fabric, derived, SPEC.md D79). A Service names them in
          `loadBalancerSourceRanges`; the admission policy
          `clan-service-sources` refuses any range outside the members,
          the pods and this list. A LoadBalancer Service without ranges
          gets the members and the pods. Its backends also need the label
          `clan.lol/outside=allow` (`outsideIngress.policy`).
        '';
      };
      admission = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Render the admission policies `clan-service-sources`: refuse a
          Service that would answer every source (type NodePort,
          `externalIPs`, a range outside the allowed set) and give a
          LoadBalancer Service without ranges the members and the pods.
          A namespace labelled `clan.lol/service-sources=any` and
          `kube-system` are not judged. Turn it off only when day-2
          admission gives the same guarantee.
        '';
      };
    };

    # Pod Security (SPEC.md D78, owner decision O4).
    podSecurity = {
      enforce = lib.mkOption {
        type = lib.types.enum [
          "privileged"
          "baseline"
          "restricted"
        ];
        default = "baseline";
        description = ''
          The Pod Security level every namespace enforces unless it sets
          its own `pod-security.kubernetes.io/enforce` label (the opt-out,
          for example `privileged`). `restricted` is always warned about
          and audited. `kube-system` is exempt (the Cilium agent is
          privileged and on the host network).
        '';
      };
    };

    # The API server's audit log (SPEC.md D78).
    audit = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Write the API server's audit log on every server at the
          `Metadata` level (who did what to which object; never a request
          or response body), without the health probes, rotated: 100 MB a
          file, 10 files, 30 days. Path:
          `/var/lib/rancher/<distro>/server/logs/audit.log`.
        '';
      };
    };

    # The node firewall (SPEC.md §6.12, D76; lib/kube-cluster/firewall.nix).
    firewall = {
      kubeletFromPods = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Open the kubelet (10250) to the cluster's pod CIDRs. Off by
          default: the kubelet answers the servers only (the API server
          reads logs and runs exec). Turn it on for a metrics scraper
          that runs in a pod (metrics-server).
        '';
      };
    };

    distroDefaults = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Restore the distro's stock packaged components (D42). false
          (default) = uniform minimal base: the distro service passes the
          flags that disable the packaged Traefik/ingress, metrics-server,
          local-storage, snapshot controller, the helm-controller, and
          other distro add-ons. true (rke2/k3s only) = the service refrains
          from disabling them, so stock components deploy and are
          configured through the distro's own HelmChartConfig surface
          (day-2, never clan-rendered). servicelb/klipper stays disabled in
          BOTH modes — Cilium Node IPAM (D41) replaces it. The bundled
          rke2-cilium chart is ALWAYS disabled — canonical Cilium comes
          from the bootstrap bundle (§6.4).
        '';
      };
    };

    coredns = {
      rewrites = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          CoreDNS rewrite directives — the argument part of a CoreDNS
          rewrite directive, one entry per line. Rendered into the bundle
          as the coredns-custom ConfigMap (kube-system), consumed by the
          distro CoreDNS where it imports /etc/coredns/custom/*.override
          (k3s does; rke2 in the minimal base runs no distro CoreDNS).
        '';
      };
      helmValues = lib.mkOption {
        type = lib.types.attrs;
        default = {};
        description = ''
          Unsupported: clan never renders chart values for the distro's
          CoreDNS (the HelmChartConfig machinery was removed in phase 3).
          Must stay empty; eval-asserted.
        '';
      };
    };

    packages = {
      rke2 = lib.mkOption {
        type = lib.types.nullOr lib.types.anything;
        default = null;
        description = "The RKE2 distribution package. null lets the rke2 service pick nixpkgs.rke2.";
      };
      k3s = lib.mkOption {
        type = lib.types.nullOr lib.types.anything;
        default = null;
        description = "The k3s distribution package. null lets the k3s service pick nixpkgs.k3s.";
      };
      images = lib.mkOption {
        type = lib.types.listOf lib.types.anything;
        default = [];
        description = ''
          Airgap image tarballs / packages. Empty = the service default:
          the distro runtime airgap images plus the artifact flake's
          digest-pinned Cilium image tarballs (matching the bundle's
          manifest exactly).
        '';
      };
    };
  };
}
