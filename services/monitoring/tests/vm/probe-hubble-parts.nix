# probe-1206 part B helpers: the Hubble pieces of the pinned chart (throwaway).
{
  lib,
  inputs,
}: let
  hubbleImages = pkgs: [
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-relay";
      imageDigest = "sha256:d0b3f5b944adc4a79f82ac51bcdc2d723b734c2c97872d8551626ad48b3c5538";
      hash = "sha256-uQ0IfiPXllAsYstNd52cw/yoS2YENFrdfWM/sqwjzyk=";
      finalImageTag = "v1.20.5";
    })
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-ui-backend";
      imageDigest = "sha256:83b3fc763f3d49948c306bf49b08277383e195904b9ca5c0c0022b2112628787";
      hash = "sha256-uStaFRhhxie+j7vhKA+meSWiX/p7FPMe5IxDfVMZmVU=";
      finalImageTag = "v0.13.6";
    })
    (pkgs.dockerTools.pullImage {
      imageName = "quay.io/cilium/hubble-ui";
      imageDigest = "sha256:049a80a03585c043d0c3121bdc518c72b0fd42bae07e4bcce0fdb8f1e88041d0";
      hash = "sha256-Q+YA34Kj/eJoA8I+Xm0ng7jgo6mEWsPP/54dZw1kJnU=";
      finalImageTag = "v0.13.6";
    })
  ];

  # The Hubble objects of the pinned chart (1.20.5), rendered with
  # supplied certificates (existingSecret), Relay and UI on.
  hubbleValues = {
    hubble = {
      enabled = true;
      tls = {
        enabled = true;
        auto.enabled = false;
        server.existingSecret = "hubble-server-certs";
      };
      metrics = {
        enableOpenMetrics = true;
        enabled = ["dns" "drop" "tcp" "flow" "icmp" "httpV2:exemplars=true;labelsContext=source_ip,source_namespace,source_workload,destination_ip,destination_namespace,destination_workload,traffic_direction"];
      };
      redact = {
        enabled = true;
        http = {
          urlQuery = true;
          userInfo = true;
          headers.deny = ["Authorization" "Cookie"];
        };
      };
      relay = {
        enabled = true;
        image.useDigest = false;
        tls.client.existingSecret = "hubble-relay-client-certs";
      };
      ui = {
        enabled = true;
        frontend.image.useDigest = false;
        backend.image.useDigest = false;
      };
    };
  };
  hubbleObjects = pkgs: let
    manifest = inputs.org-pkgs.lib.renderChart pkgs {
      name = "cilium";
      namespace = "kube-system";
      chart = pkgs.fetchurl {
        url = "https://helm.cilium.io/cilium-1.20.5.tgz";
        hash = "sha256-DHWS63UXns9G3T7CIUWRbwFkxEASFOoVr7WyMLHRGiE=";
      };
      values = hubbleValues;
    };
  in
    pkgs.runCommand "hubble-objects.yaml" {nativeBuildInputs = [pkgs.yq-go];} ''
      yq 'select(.kind != null and (.metadata.name | test("^hubble")))' ${manifest} > $out
    '';
  # what the chart adds to cilium-config and the agent DaemonSet (read
  # from the same render, written out by hand)
  hubbleConfig = builtins.toJSON {
    data = {
      "enable-hubble" = "true";
      "hubble-socket-path" = "/var/run/cilium/hubble.sock";
      "hubble-metrics-server" = ":9965";
      "hubble-metrics-server-enable-tls" = "false";
      "enable-hubble-open-metrics" = "true";
      "hubble-metrics" = lib.concatStringsSep " " hubbleValues.hubble.metrics.enabled;
      "hubble-network-policy-correlation-enabled" = "true";
      "hubble-redact-enabled" = "true";
      "hubble-redact-http-urlquery" = "true";
      "hubble-redact-http-userinfo" = "true";
      "hubble-redact-http-headers-deny" = "Authorization Cookie";
      "hubble-listen-address" = ":4244";
      "hubble-disable-tls" = "false";
      "hubble-tls-cert-file" = "/var/lib/cilium/tls/hubble/server.crt";
      "hubble-tls-key-file" = "/var/lib/cilium/tls/hubble/server.key";
      "hubble-tls-client-ca-files" = "/var/lib/cilium/tls/hubble/client-ca.crt";
    };
  };
  hubbleDaemonSet = builtins.toJSON {
    spec.template.spec = {
      volumes = [
        {
          name = "hubble-tls";
          projected = {
            defaultMode = 256;
            sources = [
              {
                secret = {
                  name = "hubble-server-certs";
                  optional = true;
                  items = [
                    {
                      key = "tls.crt";
                      path = "server.crt";
                    }
                    {
                      key = "tls.key";
                      path = "server.key";
                    }
                    {
                      key = "ca.crt";
                      path = "client-ca.crt";
                    }
                  ];
                };
              }
            ];
          };
        }
      ];
      containers = [
        {
          name = "cilium-agent";
          volumeMounts = [
            {
              name = "hubble-tls";
              mountPath = "/var/lib/cilium/tls/hubble";
              readOnly = true;
            }
          ];
        }
      ];
    };
  };
in {
  inherit hubbleImages hubbleObjects hubbleConfig hubbleDaemonSet;
}
