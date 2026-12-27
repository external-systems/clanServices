# The Secrets of an `ingress` instance whose values are clan vars
# (specs/ingress.md §6.5, D210): a listener's certificate and the DNS
# token of cert-manager's challenge, each only when the instance asks.
#
# Written by the clusterInit server, before the bundle creates the
# Gateway that names them. No value enters the bundle, the Nix store or
# a command line.
{lib}: let
  identity = import ../ingress-identity.nix;
  mark = "clan.lol/ingress-secrets";
in rec {
  # [{ namespace; name; type; generator; files = { <key> = <file of the
  # generator>; }; }]
  items = instances:
    lib.concatMap (instance: let
      inherit (instance) gateway dnsTokenSecret;
    in
      lib.mapAttrsToList (_: listener: {
        inherit (gateway) namespace;
        name = listener.secret;
        type = "kubernetes.io/tls";
        generator = identity.certificateGeneratorName instance.name listener.hostname;
        files = {
          "tls.crt" = "certificate";
          "tls.key" = "key";
        };
      }) (lib.filterAttrs (_: l: l.certificate == "var") gateway.listeners)
      ++ lib.optional (dnsTokenSecret != null) {
        inherit (dnsTokenSecret) namespace name;
        type = "Opaque";
        generator = identity.dnsTokenGeneratorName instance.name;
        files.${dnsTokenSecret.key} = "token";
      })
    instances;

  generators = instances:
    lib.concatMap (instance:
      map (listener:
        identity.certificateGenerator {
          instance = instance.name;
          inherit (listener) hostname;
        }) (builtins.filter (l: l.certificate == "var") (builtins.attrValues instance.gateway.listeners))
      ++ lib.optional (instance.dnsTokenSecret != null) (identity.dnsTokenGenerator {instance = instance.name;}))
    instances;

  mkUnit = {
    pkgs,
    instanceName,
    namePrefix,
    bootstrapUnit,
    serverUnit,
    kubeconfigPath,
    instances,
    # generator -> file -> path
    pathOf,
  }: let
    unitName = "${namePrefix}-${instanceName}-ingress-secrets";
    kubectl = "${pkgs.kubectl}/bin/kubectl --request-timeout=30s";
    jq = "${pkgs.jq}/bin/jq";
    wanted = items instances;
    labels = {${mark} = instanceName;};
    document = item: let
      keys = builtins.attrNames item.files;
      data = lib.concatStringsSep "," (lib.imap0 (i: key: "${builtins.toJSON key}:(\$f${toString i}|@base64)") keys);
      head = builtins.toJSON {
        apiVersion = "v1";
        kind = "Secret";
        metadata = {inherit (item) name namespace;} // {inherit labels;};
        inherit (item) type;
      };
    in ''
      ${jq} -n ${lib.concatStringsSep " " (lib.imap0 (i: key: "--rawfile f${toString i} ${pathOf item.generator item.files.${key}}") keys)} \
        ${lib.escapeShellArg "${head} + {data:{${data}}}"}
    '';
    namespace = name:
      builtins.toJSON {
        apiVersion = "v1";
        kind = "Namespace";
        metadata = {inherit name;};
      };
  in {
    clan.core.vars.generators = lib.mkMerge (map (item: {
        ${item.generator}.files = lib.genAttrs (builtins.attrValues item.files) (_: {restartUnits = ["${unitName}.service"];});
      })
      wanted);

    systemd.services.${unitName} = {
      description = "Secrets of the ingress instances of ${instanceName}, from clan vars (idempotent)";
      wantedBy = ["multi-user.target" serverUnit];
      after = [serverUnit];
      before = [bootstrapUnit];
      requires = [serverUnit];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
        ExecStart = pkgs.writeShellScript unitName ''
          set -euo pipefail
          export KUBECONFIG="${kubeconfigPath}"
          i=0
          while [ "$i" -lt 120 ]; do
            if ${kubectl} get --raw=/readyz >/dev/null 2>&1; then
              break
            fi
            i=$((i + 1))
            ${pkgs.coreutils}/bin/sleep 5
          done
          ${kubectl} get --raw=/readyz >/dev/null
          ${lib.optionalString (wanted != []) ''
            {
              ${lib.concatMapStringsSep "\n" (n: "echo ${lib.escapeShellArg (namespace n)}") (lib.unique (map (i: i.namespace) wanted))}
              ${lib.concatMapStringsSep "\n" document wanted}
            } | ${jq} -s '{apiVersion:"v1",kind:"List",items:.}' \
              | ${kubectl} apply --server-side --force-conflicts --field-manager=clan-ingress -f -
          ''}
          # What is asked for no longer goes.
          ${kubectl} get secrets -A -l ${mark}=${instanceName} -o json \
            | ${jq} -r --argjson keep ${lib.escapeShellArg (builtins.toJSON (map (i: "${i.namespace}/${i.name}") wanted))} \
              '.items[].metadata | select("\(.namespace)/\(.name)" as $id | $keep | index($id) | not) | "\(.namespace) \(.name)"' \
            | while read -r namespace name; do
                ${kubectl} delete secret -n "$namespace" "$name"
              done
        '';
      };
    };
  };
}
