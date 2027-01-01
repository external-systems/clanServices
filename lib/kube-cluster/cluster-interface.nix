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
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "fabric";
        description = ''
          The routed-fabric instance this cluster's nodes are members of:
          every member's node addresses, links, MTU and ASN come from
          that instance's node_transport export (D58). A cluster names
          a fabric or a site (`network.site`), never both and never
          neither. The clusters of one fabric form one mesh group (D54).
        '';
      };
      site = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "home";
        description = ''
          The site instance this cluster's nodes are nodes of
          (specs/site.md): every member's node addresses, link and MTU
          come from that instance's node_transport export, and pods are
          routed between the nodes without a tunnel and without a fabric
          (Cilium's `native` profile, Kubernetes IPAM). A cluster names
          a site or a fabric (`network.fabric`), never both and never
          neither. A site holds one cluster.
        '';
      };
      tailnet = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "tailnet";
        description = ''
          The headscale instance whose clients this cluster's nodes are
          (specs/tailnet-services.md §5). Headscale assigns the node
          addresses, and every node finds the others by tag at run time:
          a new server or worker needs no deploy on the others. Pods are
          routed over the tailnet without a second tunnel. Instead of a
          fabric or a site, never beside one.
        '';
      };
      people = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        example = ["super-admin" "developer"];
        description = ''
          Groups of people of the headscale instance (its server's
          `people`) whose devices reach the API port of the servers over
          the tailnet. It makes the row in the tailnet's policy and the
          entry in every server's own guard table, whose addresses are
          found at run time by the owner of the device. Who they are to
          Kubernetes is their certificate (`developers`, and the admin's).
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
      # D49: Cilium's native-routing CIDRs. A pod keeps its own address
      # toward them and is masqueraded toward everything else. The pod
      # and Service CIDRs must lie inside them (eval-asserted).
      nativeRoutingCIDRv4 = lib.mkOption {
        type = ip.types.ipv4Cidr;
        default = "10.0.0.0/8";
        example = "100.64.0.0/10";
        description = ''
          Cilium's IPv4 native-routing CIDR (`ipv4-native-routing-cidr`).
          The pod and Service CIDRs must lie inside it: the derived ones
          (10.<2id-1>/16, 10.<2id>/16) do inside the default. Change it
          when an underlay or a provider network uses 10.0.0.0/8 (pods
          would reach it unmasqueraded and lose the replies); then set
          `podCIDRv4` and `serviceCIDRv4` inside the new range. Every
          cluster of one mesh group uses the same value (fleet-asserted).
        '';
      };
      nativeRoutingCIDRv6 = lib.mkOption {
        type = ip.types.ipv6Cidr;
        default = "fd10::/16";
        description = ''
          Cilium's IPv6 native-routing CIDR (`ipv6-native-routing-cidr`).
          The pod and Service CIDRs must lie inside it (the derived
          fd10:<2id-1>::/56 and fd10:<2id>::/112 do inside the default).
          Every cluster of one mesh group uses the same value
          (fleet-asserted).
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
        '';
      };
      helmValues = lib.mkOption {
        type = lib.types.attrs;
        default = {};
        description = ''
          Overrides of the per-cluster Cilium facts only (specs/kube.md §4,
          D95): `devices`, `operator.replicas`, and keys that must equal
          their derived value (MTU, direct routing device, NodePort
          addresses, native-routing CIDRs, `clustermesh.maxConnectedClusters`).
          Every static value is the pkgs profile's; any other key is an eval
          error, and so is a value that contradicts a derived one.
        '';
      };
    };

    # LB-IPAM pools (D8, DP-K21): rendered into the bootstrap bundle as
    # CiliumLoadBalancerIPPool CRs. Every LoadBalancer address comes from
    # one of them; no pool holds a node's own address.
    pools = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            blocks = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "Address inventory: CIDR blocks served by this pool.";
            };
            public = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = ''
                The pool's addresses are reached from outside the fabric
                (the internet, a provider's network). A Service that
                names a public pool may take any source range; every
                other Service stays inside the cluster's allowed sources
                (DP-K21). A Service draws from a pool by the label
                `clan.lol/pool: <pool name>`.
              '';
            };
            delivery = lib.mkOption {
              type = lib.types.enum [
                "node-bgp"
                "shared-bgp"
              ];
              description = ''
                How traffic reaches pool addresses + failure semantics
                (D8). An address that moves between machines is a
                `floating` edge entry, moved by the `floating-ip`
                service (DP-K22), not a pool kind. node-bgp is the
                owner-only BGP delivery: exactly one `owner` machine
                advertises the pool's exact /32+/128 VIPs (no cross-node
                ECMP), on the BGP plane (always rendered) and
                loadBalancerClass: io.cilium/bgp-control-plane on drawing
                Services (Cilium announces only that class or unset).
                shared-bgp likewise requires the BGP plane and the
                bgp-control-plane class; every healthy eligible node
                advertises (FRR/upstream ECMP, ETP-Local withdrawal).
                These pools are reached over the fabric; a public
                address is an `edge` entry (specs/edge-ecmp.md).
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
          };
        }
      );
      default = {};
      description = ''
        CiliumLoadBalancerIPPool definitions (D8, DP-K21). A Service
        draws from a pool by the label `clan.lol/pool: <name>` and the
        class io.cilium/bgp-control-plane; a Service that names no pool
        gets no address.
      '';
    };

    # BGP v2 control plane (D9 revised): always rendered (D83). It
    # delivers the BGP pool VIPs, the fabric pool's among them (D10,
    # always rendered), and the pod-pool advertisements native routing
    # requires (D49).
    bgp = {
      ciliumASN = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 4294967295);
        default = null;
        description = ''
          The Cilium-side BGP ASN. null derives a deterministic private
          32-bit ASN from the instance name (D9). Pin only to escape a
          fleet-wide ASN collision (fleet-asserted).
        '';
      };
    };

    # The private fleet fabric (D10, round 17): one private shared-bgp
    # pool derived from the cluster's CIDR space, carrying the pinned
    # internal ClusterMesh apiserver IPv4 VIP at host offset 79 (D60).
    # Member-facing private DNS is wholly day-2 (D22 amended).
    fabric = {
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
          Fabric pool IPv6 block. null derives fd11:<ciliumId>::/120 (256 addresses, like the IPv4 /24; the fabric carries at most 1024 LoadBalancer routes per cluster and family, DP-F5).
        '';
      };
    };

    # The Services of the tailnet's people (D302).
    privatePool = {
      enable =
        lib.mkEnableOption ""
        // {
          description = ''
            The pool `private`: LoadBalancer addresses every user of the
            tailnet reaches, and nobody else (D302). A Service asks for one
            with the label `clan.lol/pool: private`; without
            `loadBalancerSourceRanges` of its own it answers the tailnet.
            Its pods need the label `clan.lol/outside`, `tailnet` or
            `allow`. Every node with a ready pod of the Service announces
            the address to the tailnet; a Linux client takes it with
            `--accept-routes`.
          '';
        };
      ipv4Block = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv4Cidr;
        default = null;
        description = "Its IPv4 block. null derives 10.<128+ciliumId>.0.0/16, for ids up to 63; a higher id needs a block of its own.";
      };
      ipv6Block = lib.mkOption {
        type = lib.types.nullOr ip.types.ipv6Cidr;
        default = null;
        description = "Its IPv6 block. null derives fd12:<ciliumId>::/112, as many addresses as the IPv4 /16.";
      };
    };

    # D60 normalized ClusterMesh settings (replaces the old flat meshPeers
    # knob — breaking, no migration shims).
    mesh = {
      # D166: a cluster on a site names its mesh group itself.
      group = lib.mkOption {
        type = lib.types.nullOr (lib.types.strMatching "[a-z0-9]([-a-z0-9]*[a-z0-9])?");
        default = null;
        example = "prod";
        description = ''
          The mesh group of a cluster on a site (`network.site`, D166):
          the sites whose clusters name the same group are linked by
          their gateways, IPv4 only (specs/site.md §5). Each such site
          needs a machine with the site's role `gateway`. The pods of
          the group's other clusters reach this cluster's pods as its
          own do, and its machines and pods keep their own addresses
          toward them. null: the cluster is linked to no other site.
          On a fabric the group is the fabric (`network.fabric`, D54):
          setting this there is an evaluation error. Cilium ClusterMesh
          between the clusters of a group on sites is not built.
        '';
      };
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

      replicas = lib.mkOption {
        type = lib.types.nullOr (lib.types.ints.between 1 500);
        default = null;
        description = ''
          Independent clustermesh-apiserver replica count behind the
          internal VIP. null (default) = min(3, eligible nodes); a user
          value must be positive and no larger than the eligible node
          count (D60).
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
    };

    # Who reaches a Service front from outside the cluster (SPEC.md D78,
    # specs/kube.md). A NodePort is always refused; the admission policies
    # always render (DP-K12).
    serviceSources = {
      allowed = lib.mkOption {
        type = lib.types.listOf ip.types.cidr;
        default = [];
        example = [
          "192.0.2.0/24"
          "2001:db8::/48"
        ];
        description = ''
          Prefixes outside the cluster that a LoadBalancer Service may name
          in `loadBalancerSourceRanges`, beside what the cluster allows
          already: the members' node addresses, the pod CIDRs, the
          fabric's `client` and `admin` leaves, its origins (the networks
          of a router's zones with `fabric = true` on the cluster's
          fabric, derived, SPEC.md D79) and the ClusterMesh peers. The
          admission policy `clan-service-sources` refuses any other range,
          in every namespace, `kube-system` included; a Service in a
          public pool may name any range. A LoadBalancer Service without
          ranges gets the pod CIDRs only. Its backends also need the label
          `clan.lol/outside=allow` (the pod guard `clan-outside-to-pods`,
          which always renders).
        '';
      };
    };

    developers = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-z][a-z0-9-]*");
      default = [];
      example = ["dan"];
      description = ''
        People who work on the apps and not on the cluster. Each gets a
        kubeconfig of their own in the clan var
        `kube-developer-<name>-<instance>`, valid ten years; generated
        again and deployed to the clusterInit server, the old one has no
        rights. They read the cluster, without any Secret, and change
        Deployments, pods, Services and the like in namespaces with the
        label `clan.lol/developers=allow` where no pod may be privileged.
        In such a namespace a pod may still mount every Secret and use
        every service account: put nothing there a developer must not
        have. They change no role, node or namespace.
      '';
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
      hostPolicy = lib.mkOption {
        type = lib.types.enum ["off" "audit" "enforce"];
        default = "audit";
        description = ''
          Cilium's host policy on a cluster that names a site
          (`network.site`): the second gate of a node, rendered from the
          same matrix as the nftables input rules (D151). It does
          nothing on a cluster that names a fabric: Cilium's host
          firewall is off there.

          `off`: no host policy. `audit` (the default): every node
          loads the policy, and a unit keeps its host endpoint in audit
          mode, so Cilium logs what the policy would drop and drops
          nothing; the nftables rules stay the gate. `enforce`: Cilium
          drops what the policy does not name. Read the audit verdicts
          (`cilium-dbg monitor -t policy-verdict`) before choosing it:
          what another service of the machine opens with an nftables
          rule of its own is not in the policy.
        '';
      };
    };

    coredns = {
      rewrites = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          CoreDNS rewrite directives — the argument part of a CoreDNS
          rewrite directive, one entry per line. Folded into the Corefile
          of the clan CoreDNS the bundle renders (both distros run it).
        '';
      };
    };

    # The distro's registries.yaml: mirrors and pull-through caches. No
    # secret enters the Nix store: a password comes from a clan vars
    # prompt or from a file on the machine, read when the file is
    # written (before the distro starts).
    registries = let
      runtimePath = lib.types.addCheck (lib.types.strMatching "/.+") (path: !(lib.hasPrefix "/nix/store" path));
    in {
      mirrors = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              endpoints = lib.mkOption {
                type = lib.types.listOf (lib.types.strMatching "https?://.+");
                example = ["https://mirror.example.org"];
                description = "Where to pull this registry's images from, in order. The registry itself is the last fallback.";
              };
              rewrite = lib.mkOption {
                type = lib.types.attrsOf lib.types.str;
                default = {};
                example = {"^library/(.*)" = "dockerhub/library/$1";};
                description = "Repository rewrites for the mirror (regular expression to replacement).";
              };
            };
          }
        );
        default = {};
        example = {
          "docker.io".endpoints = ["https://mirror.example.org"];
        };
        description = ''
          Registry mirrors (`registries.yaml` `mirrors`), by registry host
          name (`docker.io`, `ghcr.io`, `*` for every registry). Day-2
          images then pull through a cache instead of each node pulling
          from the internet.
        '';
      };
      configs = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              auth = {
                username = lib.mkOption {
                  type = lib.types.nullOr lib.types.str;
                  default = null;
                  description = "The user name for this registry or mirror.";
                };
                passwordFile = lib.mkOption {
                  type = lib.types.nullOr runtimePath;
                  default = null;
                  example = "/run/secrets/registry-password";
                  description = "A file on the machine that holds the password (never a store path). Read when registries.yaml is written.";
                };
                passwordPrompt = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = "Take the password from a shared clan vars prompt of the instance (`kube-registries-<instance>`, file `<host>-password`), asked once by `clan vars generate`.";
                };
              };
              tls = {
                caFile = lib.mkOption {
                  type = lib.types.nullOr runtimePath;
                  default = null;
                  description = "A CA certificate file on the machine that signs the registry's certificate.";
                };
                insecureSkipVerify = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = "Do not verify the registry's certificate.";
                };
              };
            };
          }
        );
        default = {};
        description = ''
          Per-host registry settings (`registries.yaml` `configs`): auth
          and TLS, keyed by the registry or mirror host (`host[:port]`).
        '';
      };
    };

    # specs/topolvm.md (D155, D157, D171, D175, D181)
    storage.topolvm = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Render TopoLVM for this cluster: node-local volumes carved out
          of an LVM volume group on each node (specs/topolvm.md). `lvmd`
          runs on the host as a systemd service; the controller, the node
          plugin and the StorageClasses come with the bootstrap bundle. A
          machine takes part when it names a device class
          (`nodeDeviceClasses`). The volume group and the thin pool are
          the machine's own (disko): the service never creates, extends,
          removes or wipes one. Cluster-level.
        '';
      };
      scoring = lib.mkOption {
        type = lib.types.enum ["capacity" "extender"];
        default = "capacity";
        description = ''
          How a node is chosen by free space (D175), one per cluster.
          `capacity`: Kubernetes' storage capacity tracking, with the
          scheduler's `StorageCapacityScoring` feature gate turned on
          where it is not the default (before Kubernetes 1.37).
          `extender`: the TopoLVM scheduler on every server, the pod
          webhook it needs and a scheduler configuration that names it.
          The webhook's CA and certificate are clan vars; there is no
          cert-manager. While the webhook is down no pod is created
          outside `kube-system` and TopoLVM's namespace.
        '';
      };
      snapshots = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Snapshots, restores and clones of thin volumes: the snapshot
          sidecar and the VolumeSnapshotClass `topolvm`, and on k3s the
          VolumeSnapshot CRDs and the snapshot controller. Needs a thin
          device class. A restored or cloned volume lands on the node of
          its source.
        '';
      };
      deviceClasses = lib.mkOption {
        type = lib.types.attrsOf (
          lib.types.submodule {
            options = {
              volumeGroup = lib.mkOption {
                type = lib.types.strMatching "[A-Za-z0-9_+.][A-Za-z0-9_+.-]*";
                example = "k8s";
                description = "The LVM volume group of the class. It must exist on every machine that names the class before `lvmd` starts.";
              };
              default = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "The class a StorageClass without a device class uses (`lvmd`'s default). Exactly one class of the cluster.";
              };
              type = lib.mkOption {
                type = lib.types.enum ["thick" "thin"];
                default = "thick";
                description = "`thick`: a volume is a logical volume of the group. `thin`: a volume is a thin volume of `thinPool`; snapshots and clones need it.";
              };
              spareGb = lib.mkOption {
                type = lib.types.ints.unsigned;
                default = 10;
                description = "GiB of the volume group that a thick class never hands out (`spare-gb`).";
              };
              thinPool = lib.mkOption {
                type = lib.types.nullOr (lib.types.strMatching "[A-Za-z0-9_+.][A-Za-z0-9_+.-]*");
                default = null;
                example = "pool0";
                description = "The thin pool of a thin class, inside `volumeGroup`. It must exist: TopoLVM never creates one.";
              };
              overprovisionRatio = lib.mkOption {
                type = lib.types.nullOr lib.types.number;
                default = null;
                example = 2;
                description = "How many times its size a thin pool may promise (1 or more): the class offers ratio times the pool's size, less what its volumes were promised.";
              };
              storageClass = {
                fsType = lib.mkOption {
                  type = lib.types.enum ["xfs" "ext4" "btrfs"];
                  default = "xfs";
                  description = "The filesystem of a volume of the class's StorageClass.";
                };
                reclaimPolicy = lib.mkOption {
                  type = lib.types.enum ["Delete" "Retain"];
                  default = "Delete";
                  description = "What happens to a volume when its claim is deleted.";
                };
                allowVolumeExpansion = lib.mkOption {
                  type = lib.types.bool;
                  default = true;
                  description = "Let a claim of the class grow.";
                };
                default = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                  description = "Make the StorageClass the cluster's default. At most one.";
                };
              };
            };
          }
        );
        default = {};
        example = {
          ssd = {
            volumeGroup = "k8s";
            default = true;
          };
          thin = {
            volumeGroup = "k8s";
            type = "thin";
            thinPool = "pool0";
            overprovisionRatio = 2;
          };
        };
        description = ''
          The device classes of the cluster, by name (lower-case letters,
          digits and `-`). Each becomes a StorageClass `topolvm-<name>`
          that provisions on the machines naming the class. A
          StorageClass's filesystem, reclaim policy and binding mode
          cannot change once applied (Kubernetes refuses it): delete the
          StorageClass first.
        '';
      };
    };

    packages = {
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
