# Distro-neutral clan vars generators for a Kubernetes cluster (rke2/k3s):
# join tokens, the pre-generated cluster PKI, the per-node kube-apiserver
# load balancer (haproxy) healthcheck material, and the admin kubeconfig.
# Bootstrap plane only (SPEC.md D35): no application-plane secrets.
#
# Every generator is SHARED (share = true): one CA tree / token set per
# cluster instance, generated once, consumed by every member.
# Zero user input — `clan vars generate` derives everything.
#
# Role placement is the distro service's decision:
#   - agent token + haproxy material: EVERY node (agents join/serve
#     through their local haproxy; the healthcheck client cert deploys
#     to all);
#   - server token, PKI, admin kubeconfig: servers only (the server
#     token joins the control plane; the CA keys never leave it);
#   - ClusterMesh CA + leaf set: the clusterInit server only (its
#     secrets oneshot is the one reader).
#
# Naming is distro-neutral: kube-<what>-<instance>. The PKI layout the
# certificates are synced INTO differs per distro (rke2 vs k3s tls dirs) —
# that is nixos.mkPkiSync's parameter, not the generator's.
{lib}: let
  developers = import ./developers.nix {inherit lib;};
  metricsCertName = instanceName: cluster: "monitoring-${instanceName}-kube-${cluster}";
  # One join token generator: `role` names the var, `kind` is the
  # token's role word (`server` or `node`).
  mkTokenGenerator = {
    pkgs,
    instanceName,
    role,
    kind,
  }: {
    "kube-${role}-token-${instanceName}" = {
      share = true;
      dependencies = ["kube-pki-${instanceName}"];
      files."${role}-token" = {};
      runtimeInputs = [
        pkgs.openssl
        pkgs.coreutils
      ];
      script = ''
        set -euo pipefail
        pin=$(tr -d '\n' < "$in/kube-pki-${instanceName}/ca-hash")
        printf 'K10%s::${kind}:%s\n' "$pin" "$(openssl rand -hex 32)" > "$out/${role}-token"
      '';
    };
  };
  # A person's kubeconfig. `user` gets a random end, and the public file
  # `user` is the whole name.
  mkKubeconfigGenerator = {
    pkgs,
    instanceName,
    server,
    generator,
    # its name in the kubeconfig
    identity,
    user,
    organization ? null,
    deploy,
  }: {
    ${generator} = {
      share = true;
      dependencies = ["kube-pki-${instanceName}"];
      files."kubeconfig.yaml" = {
        secret = true;
        inherit deploy;
      };
      # B12: the certificate's user name, new at every generation. The
      # bundle binds the role to this user only, so a regenerated
      # kubeconfig (and a deploy of the clusterInit server) revokes the
      # old one. No `system:masters`: that group skips RBAC and cannot be
      # revoked.
      files.user.secret = false;
      runtimeInputs = with pkgs; [
        openssl
        coreutils
      ];
      script = ''
        set -euo pipefail
        # Scratch inside $out: the vars executor sandbox has no writable
        # TMPDIR; the trap removes it before vars are consumed.
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        openssl genrsa -out "$WORK_DIR/admin.key" 2048
        user="${user}-$(openssl rand -hex 8)"
        printf '%s' "$user" > "$out/user"
        openssl req -new \
          -key "$WORK_DIR/admin.key" \
          -subj "${lib.optionalString (organization != null) "/O=${organization}"}/CN=$user" \
          -out "$WORK_DIR/admin.csr"
        printf "keyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n" \
          > "$WORK_DIR/admin-ext.cnf"
        # K10 (SPEC.md §6.10): an identity lives ten years (D304), for
        # it is revoked by its user name and not by its end; every server's
        # guards unit reports the admin's 30 days ahead. Renew (or
        # revoke): `clan vars generate --regenerate --generator
        # ${generator}` on a branch, then
        # deploy the servers (same CA: the cluster is untouched; the
        # binding moves to the new user, the old certificate loses its
        # rights).
        # A random serial: -CAcreateserial would write next to the
        # read-only $in CA, and a fixed one repeats across renewals.
        openssl x509 -req -sha256 -days 3650 \
          -in "$WORK_DIR/admin.csr" \
          -CA "$in/kube-pki-${instanceName}/client-ca.crt" \
          -CAkey "$in/kube-pki-${instanceName}/client-ca.key" \
          -set_serial "0x$(openssl rand -hex 16)" \
          -extfile "$WORK_DIR/admin-ext.cnf" \
          -out "$WORK_DIR/admin.crt"
        CRT=$(base64 -w0 "$WORK_DIR/admin.crt")
        KEY=$(base64 -w0 "$WORK_DIR/admin.key")
        CA=$(base64 -w0 "$in/kube-pki-${instanceName}/server-ca.crt")
        cat > "$out/kubeconfig.yaml" <<KUBECONFIG_EOF
        apiVersion: v1
        kind: Config
        preferences: {}
        clusters:
          - name: ${instanceName}
            cluster:
              server: ${server}
              certificate-authority-data: $CA
        users:
          - name: ${identity}
            user:
              client-certificate-data: $CRT
              client-key-data: $KEY
        contexts:
          - name: ${identity}@${instanceName}
            context:
              cluster: ${instanceName}
              user: ${identity}
              namespace: default
        current-context: ${identity}@${instanceName}
        KUBECONFIG_EOF
      '';
    };
  };
in {
  # Join tokens, one per role, in the full format with the CA pin
  # (SPEC.md D78, specs/kube.md): `K10<pin>::server:<secret>`
  # and `K10<pin>::node:<secret>`. A joining node fetches /cacerts, trusts
  # only a root whose hash is the pin, and verifies the server before it
  # sends the secret. The servers answer /cacerts with the server CA
  # file, a chain of three certificates; for a bundle of more than one
  # certificate the pin is the SHA-256 of the DER of its ROOT (k3s
  # pkg/clientaccess `hashCA`; probe P5): the PKI's `ca-hash`. A wrong
  # pin fails closed: the node trusts no root and never sends the
  # secret.
  #
  # The server token joins the control plane (etcd, every CA through the
  # distro's bootstrap), so it is defined on servers only; agents join
  # with the agent token. Both depend on the PKI generator; a shared
  # generator may depend on it on a machine that does not define it.
  mkServerTokenGenerator = {
    pkgs,
    instanceName,
  }:
    mkTokenGenerator {
      inherit pkgs instanceName;
      role = "server";
      kind = "server";
    };

  mkAgentTokenGenerator = {
    pkgs,
    instanceName,
  }:
    mkTokenGenerator {
      inherit pkgs instanceName;
      role = "agent";
      kind = "node";
    };

  # The cluster PKI: a root CA + intermediate CA (kept out of the deployed
  # machine set — deploy = false, generator inputs only) and the leaf CAs
  # rke2/k3s consume: server, client, request-header, etcd peer, etcd
  # server, plus the service-account signing key. The leaf .crt files are
  # full chains (leaf + intermediate + root). ca-hash is the root CA's DER
  # sha256: the pin of the join tokens (`K10<ca-hash>::…`, D78).
  mkPkiGenerator = {
    pkgs,
    instanceName,
  }: {
    "kube-pki-${instanceName}" = {
      share = true;
      files = {
        "root-ca.pem" = {
          secret = false;
          deploy = false;
        };
        "root-ca.key" = {
          secret = true;
          deploy = false;
        };
        "intermediate-ca.pem" = {
          secret = false;
          deploy = false;
        };
        "intermediate-ca.key" = {
          secret = true;
          deploy = false;
        };
        "ca-hash" = {
          secret = false;
          deploy = false;
        };
        "server-ca.crt".secret = false;
        "server-ca.key".secret = true;
        "client-ca.crt".secret = false;
        "client-ca.key".secret = true;
        "request-header-ca.crt".secret = false;
        "request-header-ca.key".secret = true;
        "etcd-peer-ca.crt".secret = false;
        "etcd-peer-ca.key".secret = true;
        "etcd-server-ca.crt".secret = false;
        "etcd-server-ca.key".secret = true;
        "service.key".secret = true;
      };
      runtimeInputs = with pkgs; [
        openssl
        coreutils
        gawk
      ];
      script = ''
        set -euo pipefail
        # Scratch inside $out: the vars executor sandbox has no writable
        # TMPDIR; the trap removes it before vars are consumed.
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        mkdir -p "$WORK_DIR/certs"
        touch "$WORK_DIR/index"
        cat > "$WORK_DIR/ca.cnf" << 'EOF'
        [ca]
        default_ca = ca_default
        [ca_default]
        dir = ./
        database = index
        # K10: a random serial per certificate (no serial file)
        rand_serial = yes
        new_certs_dir = certs
        default_md = sha256
        policy = policy_anything
        unique_subject = no
        [policy_anything]
        commonName = supplied
        [req]
        distinguished_name = req_distinguished_name
        [req_distinguished_name]
        [v3_ca]
        subjectKeyIdentifier = hash
        authorityKeyIdentifier = keyid:always
        basicConstraints = critical, CA:true
        keyUsage = critical, digitalSignature, keyEncipherment, keyCertSign
        EOF
        cd "$WORK_DIR"
        openssl genrsa -out "$out/service.key" 2048
        openssl genrsa -out "$out/root-ca.key" 4096
        openssl req -x509 -new -nodes -sha256 -days 7300 \
          -set_serial "0x$(openssl rand -hex 16)" \
          -subj "/CN=${instanceName}-root-ca" \
          -key "$out/root-ca.key" \
          -out "$out/root-ca.pem" \
          -config ca.cnf \
          -extensions v3_ca
        openssl x509 -in "$out/root-ca.pem" -outform DER | sha256sum | cut -d' ' -f1 | tr -d '\n' > "$out/ca-hash"
        openssl genrsa -out "$out/intermediate-ca.key" 4096
        openssl req -new -nodes \
          -subj "/CN=${instanceName}-intermediate-ca" \
          -key "$out/intermediate-ca.key" | \
        openssl ca -batch -notext -days 3700 \
          -in /dev/stdin \
          -out "$out/intermediate-ca.pem" \
          -keyfile "$out/root-ca.key" \
          -cert "$out/root-ca.pem" \
          -config ca.cnf \
          -extensions v3_ca
        for TYPE in client server request-header etcd-peer etcd-server; do
          NAME="${instanceName}-''${TYPE}-ca"
          openssl ecparam -name prime256v1 -genkey -noout -out "$out/''${TYPE}-ca.key"
          openssl req -new -nodes \
            -subj "/CN=''${NAME}" \
            -key "$out/''${TYPE}-ca.key" | \
          openssl ca -batch -notext -days 3700 \
            -in /dev/stdin \
            -out "$WORK_DIR/''${TYPE}-ca.pem" \
            -keyfile "$out/intermediate-ca.key" \
            -cert "$out/intermediate-ca.pem" \
            -config ca.cnf \
            -extensions v3_ca
          cat "$WORK_DIR/''${TYPE}-ca.pem" \
              "$out/intermediate-ca.pem" \
              "$out/root-ca.pem" > "$out/''${TYPE}-ca.crt"
        done
      '';
    };
  };

  # Per-node kube-apiserver LB (haproxy) material:
  #   kubeapi-ca.crt      = the PKI's server-ca chain (public; consumed via
  #                         the store path, not deployed)
  #   kubeapi-client.pem  = the /readyz healthcheck client cert, signed by
  #                         the PKI's CLIENT ca (any authenticated user may
  #                         GET /readyz via system:public-info-viewer).
  #                         Secret — deployed 0400 owner haproxy.
  # The stats page is read-only on loopback, so it has no password.
  mkHaproxyGenerator = {
    pkgs,
    instanceName,
  }: {
    "kube-haproxy-${instanceName}" = {
      share = true;
      dependencies = ["kube-pki-${instanceName}"];
      files = {
        "kubeapi-ca.crt" = {
          secret = false;
          deploy = false;
        };
        "kubeapi-client.pem" = {
          owner = "haproxy";
          group = "haproxy";
          mode = "0400";
          restartUnits = ["haproxy.service"];
        };
      };
      runtimeInputs = with pkgs; [
        openssl
        coreutils
      ];
      script = ''
        set -euo pipefail
        cp "$in/kube-pki-${instanceName}/server-ca.crt" "$out/kubeapi-ca.crt"
        # Scratch inside $out: the vars executor sandbox has no writable
        # TMPDIR; the trap removes it before vars are consumed.
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        openssl ecparam -name prime256v1 -genkey -noout -out "$WORK_DIR/haproxy.key"
        openssl req -new \
          -key "$WORK_DIR/haproxy.key" \
          -subj "/CN=haproxy-healthcheck" \
          -out "$WORK_DIR/haproxy.csr"
        printf "keyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n" \
          > "$WORK_DIR/ext.cnf"
        # A random serial (K10): -CAcreateserial would write next to the
        # read-only $in CA, and a fixed one repeats across regenerations.
        # 3650 days on purpose: this certificate is on every node and
        # expires on one day everywhere, so a short life is an outage of
        # its own; it is regenerated with the cluster's vars.
        openssl x509 -req -days 3650 \
          -in "$WORK_DIR/haproxy.csr" \
          -CA "$in/kube-pki-${instanceName}/client-ca.crt" \
          -CAkey "$in/kube-pki-${instanceName}/client-ca.key" \
          -set_serial "0x$(openssl rand -hex 16)" \
          -extfile "$WORK_DIR/ext.cnf" \
          -out "$WORK_DIR/haproxy.crt"
        cat "$WORK_DIR/haproxy.crt" "$WORK_DIR/haproxy.key" > "$out/kubeapi-client.pem"
      '';
    };
  };

  # ClusterMesh mTLS material (D60): ONE shared CA per mesh group
  # (share = true across the group; the generator name carries the group so
  # same-group instances merge the identical definition) and per-cluster
  # dependent leaf certs. The etcdinit's user/role scheme pins the client
  # CNs: remote-<cluster> (the user every PEER dials with, authorized by
  # the peer's clustermesh-remote-users entry), local-<cluster> (the local
  # agents/kvstoremesh reader), admin-<cluster> (root role).
  #
  # SANs are eval-computed (every exported member address + the published
  # endpoint set + the fan-in name + the external dnsName): the endpoint
  # set is a public validation input — membership/placement changes re-run
  # `clan vars generate` before advertise. CA/cert material never reaches
  # exports, helm, or the Nix store: only the CA key stays deploy = false;
  # the clusterInit node's secrets-apply oneshot reads leaf runtime paths,
  # so the distro services define both generators on that node only.
  mkMeshCaGenerator = {
    pkgs,
    group,
  }: {
    "kube-clustermesh-ca-${group}" = {
      share = true;
      files = {
        "ca.crt" = {
          secret = false;
          deploy = false;
        };
        "ca.key" = {
          secret = true;
          deploy = false;
        };
      };
      runtimeInputs = [pkgs.openssl];
      script = ''
        openssl genrsa -out "$out/ca.key" 4096
        openssl req -x509 -new -nodes -sha256 -days 3650 \
          -set_serial "0x$(openssl rand -hex 16)" \
          -subj "/CN=clustermesh-${group}-ca" \
          -key "$out/ca.key" \
          -out "$out/ca.crt" \
          -addext "basicConstraints=critical,CA:true" \
          -addext "keyUsage=critical,keyCertSign,cRLSign"
      '';
    };
  };

  # The per-cluster leaf set: server (etcd/apiserver serverAuth, the SANs),
  # remote/local/admin (etcd clientAuth CNs — see above).
  # 3650 days on purpose (K10): every peer holds them, so they expire on
  # one day across the mesh. A regenerated set re-runs the clusterInit
  # node's secrets unit on deploy (restartUnits, bootstrap.nix).
  mkMeshCertGenerator = {
    pkgs,
    instanceName,
    group,
    # { dns = [ ... ]; ip = [ ... ] } — eval-computed SANs (D60).
    sans,
  }: let
    sanLine = lib.optionalString (sans.ip != [] || sans.dns != []) (
      lib.concatStringsSep "," (map (ip: "IP:${ip}") sans.ip ++ map (d: "DNS:${d}") sans.dns)
    );
    leaves = [
      {
        name = "server";
        cn = "${instanceName}-clustermesh-server";
        usage = "serverAuth";
      }
      {
        name = "remote";
        cn = "remote-${instanceName}";
        usage = "clientAuth";
      }
      {
        name = "local";
        cn = "local-${instanceName}";
        usage = "clientAuth";
      }
      {
        name = "admin";
        cn = "admin-${instanceName}";
        usage = "clientAuth";
      }
    ];
  in {
    "kube-clustermesh-${instanceName}" = {
      share = true;
      dependencies = ["kube-clustermesh-ca-${group}"];
      validation.endpoints = builtins.toJSON sans;
      files = lib.listToAttrs (
        lib.concatMap (l: [
          {
            name = "${l.name}.crt";
            value.secret = false;
          }
          {
            name = "${l.name}.key";
            value.secret = true;
          }
        ])
        leaves
        ++ [
          {
            name = "ca.crt";
            value.secret = false;
          }
        ]
      );
      runtimeInputs = with pkgs; [
        openssl
        coreutils
      ];
      script = ''
        set -euo pipefail
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        cp "$in/kube-clustermesh-ca-${group}/ca.crt" "$out/ca.crt"
        ${lib.concatMapStringsSep "\n" (l: ''
            openssl ecparam -name prime256v1 -genkey -noout -out "$out/${l.name}.key"
            openssl req -new \
              -key "$out/${l.name}.key" \
              -subj "/CN=${l.cn}" \
              -out "$WORK_DIR/${l.name}.csr"
            {
              echo "basicConstraints=CA:false"
              echo "keyUsage=digitalSignature,keyEncipherment"
              echo "extendedKeyUsage=${l.usage}"
              ${lib.optionalString (sanLine != "" && l.name == "server") ''
              echo "subjectAltName=${sanLine}"
            ''}
            } > "$WORK_DIR/${l.name}.ext"
            openssl x509 -req -sha256 -days 3650 \
              -in "$WORK_DIR/${l.name}.csr" \
              -CA "$in/kube-clustermesh-ca-${group}/ca.crt" \
              -CAkey "$in/kube-clustermesh-ca-${group}/ca.key" \
              -set_serial "0x$(openssl rand -hex 16)" \
              -extfile "$WORK_DIR/${l.name}.ext" \
              -out "$out/${l.name}.crt"
          '')
          leaves}
      '';
    };
  };

  # Hubble mTLS material (D96): ONE CA per mesh group, like ClusterMesh,
  # so a Relay of one cluster verifies the agents of every cluster of the
  # group and they verify it (mesh-wide Hubble; probe 1206 part B). The CA
  # key stays deploy = false.
  mkHubbleCaGenerator = {
    pkgs,
    group,
  }: {
    "kube-hubble-ca-${group}" = {
      share = true;
      files = {
        "ca.crt" = {
          secret = false;
          deploy = false;
        };
        "ca.key" = {
          secret = true;
          deploy = false;
        };
      };
      runtimeInputs = [pkgs.openssl];
      script = ''
        openssl ecparam -name prime256v1 -genkey -noout -out "$out/ca.key"
        openssl req -x509 -new -nodes -sha256 -days 3650 \
          -set_serial "0x$(openssl rand -hex 16)" \
          -subj "/CN=hubble-${group}-ca" \
          -key "$out/ca.key" \
          -out "$out/ca.crt" \
          -addext "basicConstraints=critical,CA:true" \
          -addext "keyUsage=critical,keyCertSign,cRLSign"
      '';
    };
  };

  # The per-cluster Hubble leaves: `server` (every agent of the cluster:
  # SAN `*.<cluster>.hubble-grpc.cilium.io`, the name a Relay dials) and
  # `relay` (the Relay's client certificate). 3650 days on purpose, like
  # the mesh leaves: every node holds them. A regenerated set re-runs the
  # clusterInit node's Hubble secrets unit on deploy.
  mkHubbleCertGenerator = {
    pkgs,
    instanceName,
    group,
  }: let
    leaves = [
      {
        name = "server";
        cn = "*.${instanceName}.hubble-grpc.cilium.io";
        ext = "subjectAltName=DNS:*.${instanceName}.hubble-grpc.cilium.io\\nextendedKeyUsage=serverAuth,clientAuth";
      }
      {
        name = "relay";
        cn = "*.hubble-relay.cilium.io";
        ext = "subjectAltName=DNS:*.hubble-relay.cilium.io\\nextendedKeyUsage=clientAuth";
      }
      # R5: Relay serves the mesh's flows with mutual TLS (pkgs profile):
      # its server certificate (the UI dials `ui.hubble-relay.cilium.io`)
      # and the UI's client certificate, both from the group CA that
      # Relay asks its clients for
      {
        name = "relay-server";
        cn = "*.hubble-relay.cilium.io";
        ext = "subjectAltName=DNS:*.hubble-relay.cilium.io\\nextendedKeyUsage=serverAuth";
      }
      {
        name = "ui";
        cn = "*.hubble-ui.cilium.io";
        ext = "subjectAltName=DNS:*.hubble-ui.cilium.io\\nextendedKeyUsage=clientAuth";
      }
    ];
  in {
    "kube-hubble-${instanceName}" = {
      share = true;
      dependencies = ["kube-hubble-ca-${group}"];
      files =
        {
          "ca.crt".secret = false;
        }
        // lib.listToAttrs (lib.concatMap (l: [
            {
              name = "${l.name}.crt";
              value.secret = false;
            }
            {
              name = "${l.name}.key";
              value.secret = true;
            }
          ])
          leaves);
      runtimeInputs = with pkgs; [
        openssl
        coreutils
      ];
      script = ''
        set -euo pipefail
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        cp "$in/kube-hubble-ca-${group}/ca.crt" "$out/ca.crt"
        ${lib.concatMapStringsSep "\n" (l: ''
            openssl ecparam -name prime256v1 -genkey -noout -out "$out/${l.name}.key"
            openssl req -new \
              -key "$out/${l.name}.key" \
              -subj "/CN=${l.cn}" \
              -out "$WORK_DIR/${l.name}.csr"
            printf 'basicConstraints=CA:false\nkeyUsage=digitalSignature,keyEncipherment\n${l.ext}\n' > "$WORK_DIR/${l.name}.ext"
            openssl x509 -req -sha256 -days 3650 \
              -in "$WORK_DIR/${l.name}.csr" \
              -CA "$in/kube-hubble-ca-${group}/ca.crt" \
              -CAkey "$in/kube-hubble-ca-${group}/ca.key" \
              -set_serial "0x$(openssl rand -hex 16)" \
              -extfile "$WORK_DIR/${l.name}.ext" \
              -out "$out/${l.name}.crt"
          '')
          leaves}
      '';
    };
  };

  # The TopoLVM pod webhook's TLS (specs/topolvm.md §4.2, D171): a CA of
  # its own and a serving certificate for the webhook Service's names.
  # No cert-manager. `ca-bundle` is the CA as the webhook configuration
  # takes it (one line of base64): public, read at evaluation. The CA key
  # is never deployed; the serving key reaches the clusterInit server
  # only, whose oneshot writes the Secret.
  mkTopolvmWebhookGenerator = {
    pkgs,
    instanceName,
    # what the certificate must cover (org-pkgs lib.topolvm.webhook.dnsNames)
    dnsNames,
  }: {
    "kube-topolvm-webhook-${instanceName}" = {
      share = true;
      files = {
        "ca.crt".secret = false;
        "ca-bundle".secret = false;
        "ca.key" = {
          secret = true;
          deploy = false;
        };
        "tls.crt".secret = false;
        "tls.key".secret = true;
      };
      runtimeInputs = with pkgs; [
        openssl
        coreutils
      ];
      script = ''
        set -euo pipefail
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        openssl ecparam -name prime256v1 -genkey -noout -out "$out/ca.key"
        openssl req -x509 -new -nodes -sha256 -days 3650 \
          -set_serial "0x$(openssl rand -hex 16)" \
          -subj "/CN=topolvm-webhook-${instanceName}-ca" \
          -key "$out/ca.key" \
          -out "$out/ca.crt" \
          -addext "basicConstraints=critical,CA:true" \
          -addext "keyUsage=critical,keyCertSign,cRLSign"
        base64 -w0 "$out/ca.crt" > "$out/ca-bundle"
        openssl ecparam -name prime256v1 -genkey -noout -out "$out/tls.key"
        openssl req -new \
          -key "$out/tls.key" \
          -subj "/CN=${builtins.head dnsNames}" \
          -out "$WORK_DIR/tls.csr"
        printf 'basicConstraints=CA:false\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectAltName=${lib.concatMapStringsSep "," (name: "DNS:${name}") dnsNames}\n' > "$WORK_DIR/tls.ext"
        openssl x509 -req -sha256 -days 3650 \
          -in "$WORK_DIR/tls.csr" \
          -CA "$out/ca.crt" \
          -CAkey "$out/ca.key" \
          -set_serial "0x$(openssl rand -hex 16)" \
          -extfile "$WORK_DIR/tls.ext" \
          -out "$out/tls.crt"
      '';
    };
  };

  # Admin kubeconfig: an operator client cert (CN clan-admin-<random>,
  # bound to cluster-admin by the bundle's ClusterRoleBinding, B12)
  # signed by the vars client CA, with `server` as the
  # API endpoint (the distro service passes the per-node haproxy endpoint:
  # https://<kubeapi FQDN>:<kubeapi LB port>). Fully derived from the
  # kube-pki vars — no prompts.
  mkAdminKubeconfigGenerator = {
    pkgs,
    instanceName,
    server,
  }:
    mkKubeconfigGenerator {
      inherit pkgs instanceName server;
      generator = "kube-admin-kubeconfig-${instanceName}";
      identity = "admin";
      user = "clan-admin";
      # every server links it and watches its last day
      deploy = true;
    };

  # D301: one for each name in `developers`. No machine gets it: the owner
  # hands it to the person.
  mkDeveloperKubeconfigGenerator = {
    pkgs,
    instanceName,
    server,
    developer,
  }:
    mkKubeconfigGenerator {
      inherit pkgs instanceName server;
      generator = developers.generatorName instanceName developer;
      identity = developer;
      user = "clan-developer-${developer}";
      organization = developers.group;
      deploy = false;
    };

  # D97, D290: the metrics-only client certificate of a monitoring
  # server. The CLI looks a generator's dependencies up on the machines
  # that declare it, and only the cluster's servers declare the PKI: so
  # the machine with the PKI declares this one too, with the same files.
  inherit metricsCertName;
  mkMetricsCertGenerator = {
    pkgs,
    # the monitoring instance
    instanceName,
    cluster,
  }: {
    ${metricsCertName instanceName cluster} = {
      share = true;
      dependencies = ["kube-pki-${cluster}"];
      files = lib.genAttrs ["client.crt" "client.key" "server-ca.crt"] (_: {});
      runtimeInputs = with pkgs; [openssl coreutils];
      # 365 days: a credential off the cluster's nodes. Renew with
      # `clan vars generate --regenerate --generator
      # ${metricsCertName instanceName cluster}` and a deploy.
      script = ''
        set -euo pipefail
        WORK_DIR=$(mktemp -d "$out/.work.XXXXXXXX")
        trap 'rm -rf "$WORK_DIR"' EXIT
        cp "$in/kube-pki-${cluster}/server-ca.crt" "$out/server-ca.crt"
        openssl ecparam -name prime256v1 -genkey -noout -out "$out/client.key"
        openssl req -new -key "$out/client.key" \
          -subj "/O=clan-monitoring/CN=clan-monitoring" \
          -out "$WORK_DIR/client.csr"
        printf 'keyUsage=digitalSignature\nextendedKeyUsage=clientAuth\n' > "$WORK_DIR/ext.cnf"
        openssl x509 -req -sha256 -days 3650 \
          -in "$WORK_DIR/client.csr" \
          -CA "$in/kube-pki-${cluster}/client-ca.crt" \
          -CAkey "$in/kube-pki-${cluster}/client-ca.key" \
          -set_serial "0x$(openssl rand -hex 16)" \
          -extfile "$WORK_DIR/ext.cnf" \
          -out "$out/client.crt"
      '';
    };
  };
}
