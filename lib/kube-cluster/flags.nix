# The distro flags an operator may set (DP-K12). There is no free-form
# distro config: `kubelet.args` and `apiServer.args` take these flags
# and no other. A flag is here when it tunes capacity or sign-in and
# cannot change what a guard means. A flag that is NOT here, and why:
#
#   kubelet     authentication and authorization (`anonymous-auth`,
#               `authorization-mode`, `client-ca-file`), ports
#               (`read-only-port`, `port`), the node's identity
#               (`hostname-override`, `node-ip`, `provider-id`), the cloud
#               provider (`cloud-provider`: there is none, DP-K16), node
#               labels and taints (`nodeLabels` is the typed option), the
#               shutdown grace periods (the drain owns them, DP-F22)
#   API server  admission (`enable-admission-plugins`,
#               `disable-admission-plugins`, `admission-control-config-file`:
#               the guards are admission policies), audit (`audit.enable`),
#               authorization (`authorization-mode`, `anonymous-auth`),
#               the Service ranges and node ports
#               (`service-cluster-ip-range`, `service-node-port-range`:
#               the firewall matrix and the host-port rules read them),
#               `feature-gates` and `runtime-config` (they can switch the
#               admission policy APIs off)
#
# A new flag is one line here, with a reason in the commit.
{
  kubelet = [
    # sizing
    "max-pods"
    "pods-per-core"
    "pod-max-pids"
    # reservations and eviction
    "system-reserved"
    "kube-reserved"
    "eviction-hard"
    "eviction-soft"
    "eviction-soft-grace-period"
    "eviction-minimum-reclaim"
    "eviction-max-pod-grace-period"
    # images
    "image-gc-high-threshold"
    "image-gc-low-threshold"
    "serialize-image-pulls"
    "registry-qps"
    "registry-burst"
    # container logs
    "container-log-max-size"
    "container-log-max-files"
    # resource managers
    "cpu-manager-policy"
    "cpu-manager-reconcile-period"
    "memory-manager-policy"
    "topology-manager-policy"
    "topology-manager-scope"
    "reserved-cpus"
    # status cadence
    "node-status-update-frequency"
  ];
  apiServer = [
    # OIDC sign-in
    "oidc-issuer-url"
    "oidc-client-id"
    "oidc-username-claim"
    "oidc-username-prefix"
    "oidc-groups-claim"
    "oidc-groups-prefix"
    "oidc-required-claim"
    "oidc-signing-algs"
    "oidc-ca-file"
    # request limits
    "max-requests-inflight"
    "max-mutating-requests-inflight"
    "request-timeout"
    "min-request-timeout"
    # how long a pod stays on a node that is gone
    "default-not-ready-toleration-seconds"
    "default-unreachable-toleration-seconds"
    # events
    "event-ttl"
  ];
}
