# The way to a cluster's API (specs/ingress.md §6.3): one HAProxy per
# instance on loopback, in front of all the cluster's servers. A server
# whose API is not ready gets no connection. The check asks `/readyz`
# with the instance's own token, so no client certificate of the cluster
# is on an entry machine. The data path is not touched: Traefik verifies
# the server's certificate itself.
{lib}: {
  unit,
  # [{ name; address; port; }]
  servers,
  port,
  # the cluster's server CA, a file
  ca,
  tokenPath,
  # a file of `server` lines made at run time, for a cluster on a tailnet
  serversFile ? null,
  pkgs,
}: let
  # in every API server's certificate, on k3s and on rke2
  serverName = "kubernetes.default.svc";
  config = pkgs.writeText "${unit}-api.cfg" ''
    global
        log stderr format short daemon

    defaults
        log global
        mode tcp
        option dontlognull
        retries 3
        timeout connect 5s
        timeout client 1m
        timeout server 1m
        # a watch is quiet for long
        timeout tunnel 1h

    frontend api
        bind 127.0.0.1:${toString port}
        default_backend servers

    backend servers
        balance roundrobin
        option httpchk
        http-check send meth GET uri /readyz ver HTTP/1.1 hdr Host ${serverName} hdr Authorization "Bearer ''${TOKEN}"
        http-check expect status 200
        default-server check check-ssl verify required verifyhost ${serverName} ca-file ${ca} sni str(${serverName}) inter 5s fall 3 rise 1 fastinter 1s downinter 2s on-marked-down shutdown-sessions
    ${lib.concatMapStringsSep "\n" (s: "    server ${s.name} ${s.address}:${toString s.port}") servers}
  '';
in {
  description = "The API servers behind ${unit}, on loopback";
  wantedBy = ["multi-user.target"];
  wants = ["network-online.target"];
  after = ["network-online.target"] ++ lib.optional (serversFile != null) "tailnet-peers.service";
  # no server is known before the tailnet names one: what writes the file
  # starts the unit
  unitConfig = {StartLimitIntervalSec = 0;} // lib.optionalAttrs (serversFile != null) {ConditionPathExists = serversFile;};
  serviceConfig = {
    ExecStart = pkgs.writeShellScript "${unit}-api" ''
      set -e
      TOKEN="$(< "$CREDENTIALS_DIRECTORY/token")"
      export TOKEN
      ${
        if serversFile == null
        then "config=${config}"
        else ''
          config="$RUNTIME_DIRECTORY/api.cfg"
          cat ${config} ${serversFile} > "$config"''
      }
      exec ${lib.getExe pkgs.haproxy} -db -f "$config"
    '';
    LoadCredential = ["token:${tokenPath}"];
    RuntimeDirectory = "${unit}-api";
    Restart = "always";
    RestartSec = 2;
    DynamicUser = true;
    CapabilityBoundingSet = "";
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_UNIX"];
    RestrictNamespaces = true;
    RestrictRealtime = true;
    SystemCallArchitectures = "native";
  };
}
