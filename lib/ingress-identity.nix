# Who an `ingress` instance is to its cluster's API server
# (specs/ingress.md §6.3; D186, D192): one user per instance and one
# bearer token, a shared clan var. The entry machines and the cluster's
# servers both declare the generator, so it has one definition: this one.
# The same for a certificate both sides may use.
let
  fileName = builtins.replaceStrings ["*"] ["wildcard"];
in rec {
  inherit fileName;
  user = instance: "clan-ingress-${instance}";
  group = "clan-ingress";
  # what opens a pod, a namespace or a route to an instance
  label = instance: "clan.lol/ingress-${instance}";
  class = instance: "ingress-${instance}";
  # The CA that clients of an instance with mutual TLS are checked
  # against, for its Gateway: a ConfigMap with `ca.crt`
  clientCa = instance: "ingress-${instance}-client-ca";
  # The routers of the entry machine's own sites start here, and no object
  # of a cluster may ask for as much.
  hostPriority = 1000000000;
  # A certificate from a clan var: a host site's, a listener's or both
  certificateGeneratorName = instance: hostname: "ingress-${instance}-certificate-${fileName hostname}";
  certificateGenerator = {
    instance,
    hostname,
  }: {
    ${certificateGeneratorName instance hostname} = {
      share = true;
      prompts = {
        certificate = {
          description = "ingress ${instance}: the certificate of ${hostname} with its chain (PEM)";
          type = "multiline";
        };
        key = {
          description = "ingress ${instance}: the private key of ${hostname} (PEM)";
          type = "multiline-hidden";
        };
      };
      files = {
        certificate = {};
        key = {};
      };
      script = ''
        cp "$prompts/certificate" "$out/certificate"
        cp "$prompts/key" "$out/key"
      '';
    };
  };
  # cert-manager's DNS token: on the cluster's server only (D211)
  dnsTokenGeneratorName = instance: "ingress-${instance}-cluster-dns";
  dnsTokenGenerator = {instance}: {
    ${dnsTokenGeneratorName instance} = {
      share = true;
      prompts.token = {
        description = "ingress ${instance}: the DNS token of cert-manager's challenge. It may edit the one zone only";
        type = "hidden";
      };
      files.token = {};
      script = ''tr -d '\n' < "$prompts/token" > "$out/token"'';
    };
  };
  # Who reads the logs of proxies in a cluster (D253): a user of its own,
  # also where an entry of the same instance reads the cluster.
  logsUser = instance: "clan-logs-${instance}";
  logsGroup = "clan-logs";
  logsGeneratorName = instance: "ingress-${instance}-logs-token";
  logsGenerator = {
    pkgs,
    instance,
  }: {
    ${logsGeneratorName instance} = {
      share = true;
      files.token = {};
      runtimeInputs = [pkgs.coreutils pkgs.openssl];
      script = ''openssl rand -hex 32 | tr -d '\n' > "$out/token"'';
    };
  };
  generatorName = instance: "ingress-${instance}-token";
  generator = {
    pkgs,
    instance,
  }: {
    "ingress-${instance}-token" = {
      share = true;
      files.token = {};
      runtimeInputs = [pkgs.coreutils pkgs.openssl];
      script = ''openssl rand -hex 32 | tr -d '\n' > "$out/token"'';
    };
  };
}
