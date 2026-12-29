# Per-node kube-apiserver / optional supervisor load balancer (haproxy)
# rendering.
#
# EVERY node — servers and agents — runs a local haproxy whose fronts
# bind loopback only (127.0.0.1 and ::1; SPEC.md D76,
# specs/kube.md). The kubeapi FQDN resolves to loopback via
# /etc/hosts, so the kubelet's bootstrap, Cilium's API endpoint
# (k8sServiceHost; the Cilium pods are host-network and read the node's
# /etc/hosts) and every joining server/agent all talk to the LOCAL
# haproxy, which balances across the servers' node addresses with TLS
# /readyz healthchecks. No other host and no pod reaches a front, and
# loopback always exists, so haproxy starts before the fabric is up.
# Every server line pins its source to this node's address: the servers
# accept members only, whatever route the kernel would pick.
#
# The kube-apiserver owns :<kubeapiPort>, so the LB listens on the
# derived lbKubeapiPort. RKE2 additionally enables a supervisor LB on
# lbSupervisorPort; k3s disables it with enableSupervisor = false. The
# healthcheck connects with TLS (check-ssl) while the DATA path stays raw TCP
# (end-to-end TLS to the apiserver): `check` ENABLES checks (check-ssl alone
# does not imply it), `check ssl` would wrap the DATA path in haproxy's own
# TLS and break clients. The check verifies the serving chain with the PKI's
# server CA, checks that the certificate names the kubeapi FQDN
# (`verifyhost`), and presents the healthcheck client cert (any
# authenticated user may GET /readyz).
#
# The stats page is read-only and listens on loopback only: it shows the
# backends and changes nothing, so it needs no password.
#
# When enabled, the supervisor backend checks /readyz THROUGH the real API
# port (check port <kubeapiPort>) — the anti-deadlock: a JOINING server's
# supervisor is L4-up but cannot serve joins (no etcd access), so an L4 port
# check would keep a dead-end backend UP. The L7 check marks it DOWN until
# the local apiserver is ready; `option allbackups` then routes the join to a
# healthy server.
{lib}: {
  mkHaproxyConfig = {
    instanceName,
    # This node's own addresses: the source of every connection to a
    # server (health checks and data). The fronts bind loopback.
    nodeIPv4,
    nodeIPv6,
    # One entry per server-role member:
    #   { name, ipv4, ipv6, backup = bool }; ipv6 null: IPv4 only
    # (a server lists ITSELF normally and the remote servers as backups;
    # agents list every server plain).
    backends,
    # The servers are found at run time (./tailnet-node.py): a marker
    # `@SERVERS_<name>@` stands for the lines of `backends`.
    runtimeServers ? false,
    # The real apiserver / supervisor ports (backend targets).
    kubeapiPort ? 6443,
    supervisorPort ? 9345,
    # The LB frontend ports this node's haproxy binds.
    lbKubeapiPort,
    lbSupervisorPort ? lbKubeapiPort + 1000,
    enableSupervisor ? true,
    # Deployed vars paths for the TLS healthchecks.
    caCrtPath,
    clientPemPath,
    # The read-only stats page, on loopback.
    statsPort ? 8404,
    # SNI the healthcheck presents; must be a serving-cert SAN (the
    # kubeapi FQDN).
    healthCheckSni,
  }: let
    safeName = lib.replaceStrings ["-"] ["_"] instanceName;
    serverLines = marker: port:
      if runtimeServers
      then "@SERVERS_${marker}@"
      else
        lib.concatMapStringsSep "\n" (
          b: let
            backup = lib.optionalString b.backup " backup";
          in
            "    server ${b.name}-4 ${b.ipv4}:${toString port} source ${nodeIPv4}${backup}"
            + lib.optionalString (b.ipv6 != null) "\n    server ${b.name}-6 [${b.ipv6}]:${toString port} source [${nodeIPv6}]${backup}"
        )
        backends;
    checkArgs = "check check-ssl verify required verifyhost ${healthCheckSni} ca-file ${caCrtPath} crt ${clientPemPath} sni str(${healthCheckSni}) inter 5s fall 3 rise 2 fastinter 1s downinter 10s on-marked-down shutdown-sessions";
    supervisorConfig = lib.optionalString enableSupervisor ''
      # HAProxy 3.3 forbids a frontend and backend sharing a name — the
      # supervisor LB gets distinct names (the kubeapi pair already
      # differs: _kubeapi frontend -> _api backend).
      frontend ${safeName}_supervisor
          bind 127.0.0.1:${toString lbSupervisorPort}
          bind [::1]:${toString lbSupervisorPort}
          mode tcp
          option tcplog
          default_backend ${safeName}_supervisor_lb

      backend ${safeName}_supervisor_lb
          mode tcp
          balance roundrobin
          option allbackups
          # L7 /readyz THROUGH the supervisor (it proxies to the local
          # apiserver) — the ANTI-DEADLOCK check: a JOINING server's
          # supervisor is L4-up but cannot serve joins (no etcd access),
          # so an L4 port check keeps the local backend UP and the join
          # loops into its own dead-end backend. The L7 check marks it
          # DOWN until the local apiserver is ready and `option
          # allbackups` routes the join to a healthy server. The check
          # probes the REAL API PORT (check port <kubeapiPort>) with TLS —
          # the supervisor itself does not serve /readyz.
          option httpchk GET /readyz
          http-check expect status 200
          default-server check check-ssl port ${toString kubeapiPort} verify required verifyhost ${healthCheckSni} ca-file ${caCrtPath} crt ${clientPemPath} sni str(${healthCheckSni}) inter 5s fall 3 rise 2 fastinter 1s downinter 10s on-marked-down shutdown-sessions
      ${serverLines "supervisor" supervisorPort}
    '';
  in ''
    global
        # stderr is the unit's journal. HAProxy 3.5 moves itself into an
        # empty chroot, where /dev/log does not exist: every line was lost.
        log stderr format short daemon

    defaults
        log     global
        mode    tcp
        option  tcplog
        option  dontlognull
        retries 3
        timeout connect 5s
        timeout client  1m
        timeout server  1m
        # an idle `kubectl exec`, `logs -f` or port-forward is one
        # upgraded connection: not cut after a minute
        timeout tunnel  1h

    listen stats
        mode http
        bind 127.0.0.1:${toString statsPort}
        bind [::1]:${toString statsPort}
        stats enable
        stats uri /stats
        stats refresh 60s

    frontend ${safeName}_kubeapi
        bind 127.0.0.1:${toString lbKubeapiPort}
        bind [::1]:${toString lbKubeapiPort}
        mode tcp
        option tcplog
        default_backend ${safeName}_api

    backend ${safeName}_api
        mode tcp
        balance roundrobin
        option allbackups
        option httpchk GET /readyz
        http-check expect status 200
        default-server ${checkArgs}
    ${serverLines "api" kubeapiPort}

    ${supervisorConfig}
  '';
}
