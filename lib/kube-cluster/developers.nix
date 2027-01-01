# People who work on a cluster's apps and not on the cluster (D301).
#
# Each has a client certificate of their own (./vars.nix), whose user name
# is new at every generation: the binding names that user only, so a new
# certificate revokes the old one. The group in the certificate binds
# nothing; the admission policy knows a developer by it.
#
# RBAC says what they may do, and cannot leave a namespace out. Who may run
# a pod in a namespace has all that is in it: its Secrets through a volume,
# the rights of its service accounts. So the policy lets a developer write
# only where a namespace's label allows it, and never where a pod may be
# privileged: such a pod is root on the node. No developer can write the
# label.
_: let
  rbac = "rbac.authorization.k8s.io";
  group = "clan:developers";
  name = "clan-developer";
  label = "clan.lol/developers";
  enforceLabel = "pod-security.kubernetes.io/enforce";
  read = ["get" "list" "watch"];
  write = ["create" "update" "patch" "delete" "deletecollection"];
  # [group resources]: written in an open namespace, read everywhere
  apps = [
    ["" ["configmaps" "persistentvolumeclaims" "pods" "services"]]
    ["apps" ["daemonsets" "deployments" "deployments/scale" "replicasets" "replicasets/scale" "statefulsets" "statefulsets/scale"]]
    ["autoscaling" ["horizontalpodautoscalers"]]
    ["batch" ["cronjobs" "jobs"]]
    ["networking.k8s.io" ["ingresses" "networkpolicies"]]
    ["policy" ["poddisruptionbudgets"]]
  ];
  # read only. No Secret, and no word of it is a wildcard.
  others = [
    ["" ["endpoints" "events" "limitranges" "namespaces" "nodes" "persistentvolumes" "pods/log" "pods/status" "resourcequotas" "serviceaccounts" "services/status"]]
    ["apiextensions.k8s.io" ["customresourcedefinitions"]]
    ["apps" ["controllerrevisions"]]
    ["discovery.k8s.io" ["endpointslices"]]
    ["events.k8s.io" ["events"]]
    ["gateway.networking.k8s.io" ["gatewayclasses" "gateways" "grpcroutes" "httproutes"]]
    ["metrics.k8s.io" ["nodes" "pods"]]
    ["storage.k8s.io" ["storageclasses"]]
  ];
  rule = verbs: row: {
    apiGroups = [(builtins.elemAt row 0)];
    resources = builtins.elemAt row 1;
    inherit verbs;
  };
in {
  inherit group label;
  generatorName = instanceName: developer: "kube-developer-${developer}-${instanceName}";

  # users: the names in the certificates. enforce: the cluster's Pod
  # Security level for a namespace without a label.
  objects = {
    users,
    enforce,
    labels,
  }: let
    metadata = {inherit name labels;};
  in
    if users == []
    then []
    else [
      {
        apiVersion = "${rbac}/v1";
        kind = "ClusterRole";
        inherit metadata;
        rules =
          map (rule (read ++ write)) apps
          ++ map (rule read) others
          ++ [
            {
              apiGroups = [""];
              resources = ["pods/attach" "pods/exec" "pods/portforward"];
              verbs = ["create" "get"];
            }
            {
              apiGroups = [""];
              resources = ["pods/eviction"];
              verbs = ["create"];
            }
          ];
      }
      {
        apiVersion = "${rbac}/v1";
        kind = "ClusterRoleBinding";
        inherit metadata;
        roleRef = {
          apiGroup = rbac;
          kind = "ClusterRole";
          inherit name;
        };
        subjects =
          map (user: {
            apiGroup = rbac;
            kind = "User";
            name = user;
          })
          users;
      }
      {
        apiVersion = "admissionregistration.k8s.io/v1";
        kind = "ValidatingAdmissionPolicy";
        inherit metadata;
        spec = {
          failurePolicy = "Fail";
          # exec and port-forward are CONNECT
          matchConstraints.resourceRules = [
            {
              apiGroups = ["*"];
              apiVersions = ["*"];
              operations = ["*"];
              resources = ["*/*"];
              scope = "Namespaced";
            }
          ];
          matchConditions = [
            {
              name = "a-developer";
              expression = "has(request.userInfo.groups) && '${group}' in request.userInfo.groups";
            }
          ];
          variables = [
            {
              name = "labels";
              expression = "has(namespaceObject.metadata.labels) ? namespaceObject.metadata.labels : {}";
            }
          ];
          validations = [
            {
              expression = "request.namespace != 'kube-system' && '${label}' in variables.labels && variables.labels['${label}'] == 'allow'";
              message = "developers change only namespaces with the label ${label}=allow";
            }
            {
              expression = "('${enforceLabel}' in variables.labels ? variables.labels['${enforceLabel}'] : '${enforce}') in ['baseline', 'restricted']";
              message = "this namespace admits privileged pods, and such a pod is root on its node: no developer changes it";
            }
          ];
        };
      }
      {
        apiVersion = "admissionregistration.k8s.io/v1";
        kind = "ValidatingAdmissionPolicyBinding";
        inherit metadata;
        spec = {
          policyName = name;
          validationActions = ["Deny"];
        };
      }
    ];
}
