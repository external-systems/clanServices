# Probe W (2026-12-03): the kube mechanisms that had no VM fact.
# Prints FINDING lines and never asserts. Every command is bounded.
#   W1  the helm controller (DP-K15): what runs, who uses it, how to
#       make it inert
#   W2  the verify step (DP-K11): a forbidden Service must be refused
#   W3  every server restores a deleted guard (DP-K10)
#   W4  re-judging Services admitted while a guard was away (DP-K13)
import shlex
import time

PG_DISTRO = "@distro@"
PG_UNIT = "@serverUnit@"
PG_APPLY_UNIT = "@distro@-@distro@-bootstrap-apply"
PG_BUNDLE = "/etc/clan-bootstrap/@distro@/bundle.yaml"
PG_GUARD_KINDS = "ValidatingAdmissionPolicy ValidatingAdmissionPolicyBinding MutatingAdmissionPolicy MutatingAdmissionPolicyBinding CiliumClusterwideNetworkPolicy"


def pg_find(tag, text):
    flat = " | ".join(part.strip() for part in str(text).splitlines() if part.strip())
    print(f"FINDING {tag}: {flat[:1500]}")


def pg_sh(m, cmd, t=60):
    rc, out = m.execute(f"timeout {t} bash -c {shlex.quote(cmd)} 2>&1")
    return rc, out.strip()


def pg_wait(m, cmd, seconds):
    """Seconds until cmd succeeds, or None."""
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        if pg_sh(m, cmd, 20)[0] == 0:
            return round(time.monotonic() - start, 1)
        time.sleep(1)
    return None


PG_HELMCHART = """
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: {name}
  namespace: {ns}
spec:
  chart: probe
  repo: http://127.0.0.1:1/
"""

PG_NO_HELM = """
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata:
  name: probe-no-helm
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules:
      - apiGroups: ["helm.cattle.io"]
        apiVersions: ["*"]
        operations: ["CREATE", "UPDATE"]
        resources: ["*"]
  validations:
    - expression: "request.operation == 'UPDATE' && has(object.metadata.deletionTimestamp)"
      message: "helm.cattle.io objects are refused: the helm controller is not part of this cluster"
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata:
  name: probe-no-helm
spec:
  policyName: probe-no-helm
  validationActions: ["Deny"]
"""


def pg_service(name, ranges, kind="LoadBalancer", ns="default"):
    lines = [
        "apiVersion: v1",
        "kind: Service",
        f"metadata: {{name: {name}, namespace: {ns}}}",
        "spec:",
        f"  type: {kind}",
        "  selector: {app: probe-none}",
        "  ports: [{port: 8080, protocol: TCP}]",
    ]
    if ranges:
        lines.append("  loadBalancerSourceRanges: [" + ", ".join(f"'{r}'" for r in ranges) + "]")
    return "\n".join(lines) + "\n"


def pg_put(m, path, text):
    m.succeed(f"cat > {path} <<'PGEOF'\n{text}\nPGEOF")


def pg_helm(alpha, gamma):
    rc, out = pg_sh(alpha, "kubectl get crd -o name | grep -E 'cattle.io' | tr '\\n' ' '")
    pg_find("W1.crds", out or "none")
    has_crd = "helmcharts.helm.cattle.io" in out
    pg_find("W1.config", pg_sh(alpha, f"grep -i -E 'helm|disable' /etc/rancher/{PG_DISTRO}/config.yaml | tr '\\n' ' '")[1])
    pg_find("W1.unknown-flag", pg_sh(alpha, f"journalctl -u {PG_UNIT} --no-pager | grep -i 'Unknown flag' | sed 's/.*msg=//' | sort -u | head -5")[1] or "none")
    pg_find("W1.help", pg_sh(alpha, f"{PG_DISTRO} server --help 2>&1 | grep -i helm | sed 's/  */ /g'")[1] or "none")
    pg_find("W1.manifests", pg_sh(alpha, f"ls /var/lib/rancher/{PG_DISTRO}/server/manifests/ 2>&1 | tr '\\n' ' '")[1] or "empty")
    pg_find("W1.addons", pg_sh(alpha, "kubectl get addons.k3s.cattle.io -A --no-headers 2>&1 | awk '{print $2}' | tr '\\n' ' '")[1] or "none")
    if not has_crd:
        pg_find("W1.verdict", "no helm.cattle.io CRD: the controller is off; a HelmChart cannot be created")
        rc, out = pg_sh(alpha, "kubectl api-resources --api-group=helm.cattle.io --no-headers | wc -l")
        pg_find("W1.api-resources", out)
        return
    pg_find("W1.charts", pg_sh(alpha, "kubectl get helmcharts.helm.cattle.io -A --no-headers 2>&1 | awk '{print $1\"/\"$2}' | tr '\\n' ' '")[1] or "none")
    pg_find("W1.chartconfigs", pg_sh(alpha, "kubectl get helmchartconfigs.helm.cattle.io -A --no-headers 2>&1 | tr '\\n' ' '")[1] or "none")
    pg_find("W1.jobs", pg_sh(alpha, "kubectl get jobs -A --no-headers 2>&1 | grep -i helm | awk '{print $1\"/\"$2\" \"$3}' | tr '\\n' ';'")[1] or "none")
    pg_find("W1.pods", pg_sh(alpha, "kubectl get pods -A --no-headers 2>&1 | grep -i helm | awk '{print $1\"/\"$2\" \"$4}' | tr '\\n' ';'")[1] or "none")
    pg_find("W1.job-image", pg_sh(alpha, "kubectl get jobs -A -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image}{\"\\n\"}{end}' | grep -i helm | sort -u | tr '\\n' ' '")[1] or "none")
    pg_find("W1.images", pg_sh(alpha, "ctr --address /run/k3s/containerd/containerd.sock -n k8s.io images list -q 2>&1 | grep -i helm | tr '\\n' ' '")[1] or "none")

    # Control: today a HelmChart gets a Job.
    pg_put(alpha, "/tmp/pg-chart.yaml", PG_HELMCHART.format(name="probe-chart", ns="default"))
    rc, out = pg_sh(alpha, "kubectl create -f /tmp/pg-chart.yaml")
    pg_find("W1.control.create", f"rc={rc} {out}")
    took = pg_wait(alpha, "kubectl get job -n default helm-install-probe-chart", 40)
    pg_find("W1.control.job", f"the controller made the Job after {took} s" if took is not None else "no Job within 40 s")
    time.sleep(15)
    pg_find("W1.control.pod", pg_sh(alpha, "kubectl get pods -n default --no-headers 2>&1 | grep helm-install | awk '{print $1\" \"$3}' | tr '\\n' ';'")[1] or "no pod")
    pg_find("W1.control.pod-image-events", pg_sh(alpha, "kubectl get events -n default --no-headers 2>&1 | grep -i -E 'pull|image' | tail -3 | cut -c1-250")[1] or "none")

    # Fix: admission refuses the whole API group.
    pg_put(alpha, "/tmp/pg-no-helm.yaml", PG_NO_HELM)
    rc, out = pg_sh(alpha, "kubectl apply -f /tmp/pg-no-helm.yaml")
    pg_find("W1.fix.apply", f"rc={rc} {out}")
    time.sleep(8)
    for ns in ["default", "kube-system"]:
        pg_put(alpha, "/tmp/pg-chart2.yaml", PG_HELMCHART.format(name="probe-chart2", ns=ns))
        rc, out = pg_sh(alpha, "kubectl create -f /tmp/pg-chart2.yaml")
        pg_find(f"W1.fix.create.{ns}", f"rc={rc} {out[-300:]}")
    rc, out = pg_sh(alpha, "kubectl create -f - <<'E'\napiVersion: helm.cattle.io/v1\nkind: HelmChartConfig\nmetadata: {name: probe-cfg, namespace: kube-system}\nspec: {valuesContent: 'a: b'}\nE")
    pg_find("W1.fix.create.chartconfig", f"rc={rc} {out[-300:]}")
    # An object that exists can still be deleted (the controller removes
    # its finalizer with an update).
    pg_sh(alpha, "kubectl delete helmchart -n default probe-chart --wait=false")
    gone = pg_wait(alpha, "! kubectl get helmchart -n default probe-chart", 60)
    pg_find("W1.fix.delete-existing", f"the old HelmChart is gone after {gone} s" if gone is not None else "the old HelmChart is stuck after 60 s")
    took = pg_wait(alpha, "kubectl get jobs -A --no-headers | grep helm-install-probe-chart2", 20)
    pg_find("W1.fix.job", "a Job appeared (the fix FAILED)" if took is not None else "no Job within 20 s")
    # A manifest file in the watched directory is the other way in.
    pg_put(alpha, f"/var/lib/rancher/{PG_DISTRO}/server/manifests/pg-chart3.yaml", PG_HELMCHART.format(name="probe-chart3", ns="kube-system"))
    took = pg_wait(alpha, "kubectl get helmchart -n kube-system probe-chart3", 40)
    pg_find("W1.fix.manifest-dir", "the HelmChart from the manifests directory exists (the fix FAILED)" if took is not None else "a HelmChart file in the manifests directory made no object within 40 s")
    pg_find("W1.fix.manifest-dir.log", pg_sh(alpha, f"journalctl -u {PG_UNIT} --no-pager --since -2min | grep -i -E 'pg-chart3|probe-no-helm' | tail -2 | cut -c1-300")[1] or "none")
    pg_sh(alpha, f"rm -f /var/lib/rancher/{PG_DISTRO}/server/manifests/pg-chart3.yaml")

    # Does the distro itself still start with the refusal in place?
    before = pg_sh(gamma, f"journalctl -u {PG_UNIT} --no-pager | wc -l")[1]
    rc, _ = pg_sh(gamma, f"systemctl restart {PG_UNIT}", 420)
    took = pg_wait(alpha, "kubectl wait --for=condition=Ready node/gamma --timeout=5s", 300)
    pg_find("W1.fix.restart", f"restart rc={rc}; gamma Ready after {took} s; unit {pg_sh(gamma, f'systemctl is-active {PG_UNIT}')[1]}")
    time.sleep(30)
    pg_find("W1.fix.restart.log", pg_sh(gamma, f"journalctl -u {PG_UNIT} --no-pager | tail -n +{before} | grep -i -E 'probe-no-helm|helm.cattle.io objects are refused' | sed 's/.*msg=//' | sort | uniq -c | sort -rn | head -4 | cut -c1-300")[1] or "no refusal logged by the distro")
    pg_find("W1.fix.charts-after", pg_sh(alpha, "kubectl get helmcharts.helm.cattle.io -A --no-headers 2>&1 | awk '{print $1\"/\"$2}' | tr '\\n' ' '")[1] or "none")
    pg_find("W1.fix.nodes", pg_sh(alpha, "kubectl get nodes --no-headers | awk '{print $1\"=\"$2}' | tr '\\n' ' '")[1])


def pg_refused(m):
    """True when a forbidden Service is refused by a server dry-run."""
    rc, out = pg_sh(m, "kubectl create --dry-run=server -f /tmp/pg-open.yaml", 20)
    return rc != 0 and "clan-service-sources" in out


def pg_verify(alpha, beta, gamma):
    for m in [alpha, beta, gamma]:
        pg_put(m, "/tmp/pg-open.yaml", pg_service("pg-open", ["0.0.0.0/0"]))
        pg_put(m, "/tmp/pg-nodeport.yaml", pg_service("pg-nodeport", [], kind="NodePort"))
        pg_put(m, "/tmp/pg-plain.yaml", pg_service("pg-plain", []))
    for m in [alpha, beta, gamma]:
        start = time.monotonic()
        rc, out = pg_sh(m, "kubectl create --dry-run=server -f /tmp/pg-open.yaml", 20)
        pg_find(f"W2.open.{m.name}", f"rc={rc} in {round(time.monotonic() - start, 2)} s: {out[-260:]}")
    rc, out = pg_sh(alpha, "kubectl create --dry-run=server -f /tmp/pg-nodeport.yaml", 20)
    pg_find("W2.nodeport", f"rc={rc} {out[-200:]}")
    rc, out = pg_sh(alpha, "kubectl create --dry-run=server -o jsonpath='{.spec.loadBalancerSourceRanges}' -f /tmp/pg-plain.yaml", 20)
    pg_find("W2.control.plain", f"rc={rc} defaults={out}")
    pg_find("W2.objects-after-dry-run", pg_sh(alpha, "kubectl get svc -A --no-headers | grep -c pg- || true")[1])
    # A cluster-admin removes the binding: the objects' absence is what
    # the verify step must notice.
    pg_sh(alpha, "kubectl delete validatingadmissionpolicybinding clan-service-sources")
    took = pg_wait(alpha, "kubectl create --dry-run=server -f /tmp/pg-open.yaml", 30)
    pg_find("W2.binding-deleted", f"the forbidden Service passes the dry-run after {took} s: a verify step would fail here" if took is not None else "still refused 30 s after the binding was deleted")
    pg_find("W2.policy-listed", pg_sh(alpha, "kubectl get validatingadmissionpolicy clan-service-sources --no-headers | awk '{print $1}'")[1])


def pg_restore(alpha, beta, gamma):
    rc, out = pg_sh(alpha, f"mkdir -p /tmp/shared && cp {PG_BUNDLE} /tmp/shared/bundle.yaml && wc -c < /tmp/shared/bundle.yaml")
    pg_find("W3.bundle", f"rc={rc} bytes={out}; on beta: {pg_sh(beta, f'ls {PG_BUNDLE} 2>&1')[1][-80:]}; unit on beta: {pg_sh(beta, f'systemctl is-enabled {PG_APPLY_UNIT} 2>&1')[1]}")
    kinds = " or ".join(f'.kind == "{k}"' for k in PG_GUARD_KINDS.split())
    rc, out = pg_sh(beta, f"yq eval-all 'select({kinds})' /tmp/shared/bundle.yaml > /tmp/pg-guards.yaml && yq eval-all '[.kind + \"/\" + .metadata.name] | .[]' /tmp/pg-guards.yaml | sort | uniq | tr '\\n' ' '")
    pg_find("W3.guards", f"rc={rc} {out}")
    pg_sh(gamma, f"yq eval-all 'select({kinds})' /tmp/shared/bundle.yaml > /tmp/pg-guards.yaml")

    # (a) the binding is still deleted (W2). beta, not the init server,
    # creates what is absent.
    start = time.monotonic()
    rc, out = pg_sh(beta, "kubectl create -f /tmp/pg-guards.yaml 2>&1 | grep -v AlreadyExists | tr '\\n' ';'")
    took = round(time.monotonic() - start, 2)
    back = pg_wait(beta, "! kubectl create --dry-run=server -f /tmp/pg-open.yaml", 30)
    pg_find("W3.create-absent.beta", f"took {took} s: {out[-300:]}; the forbidden Service is refused again after {back} s")

    # (b) the pod guard: deleted, restored from gamma.
    rc, out = pg_sh(alpha, "kubectl get ciliumclusterwidenetworkpolicies --no-headers | awk '{print $1}' | tr '\\n' ' '")
    pg_find("W3.ccnp.before", out)
    pg_sh(alpha, "kubectl delete ciliumclusterwidenetworkpolicy clan-outside-to-pods")
    time.sleep(3)
    rc, out = pg_sh(gamma, "kubectl create -f /tmp/pg-guards.yaml 2>&1 | grep -v AlreadyExists | tr '\\n' ';'")
    pg_find("W3.ccnp.restore.gamma", f"{out[-200:]}; listed: {pg_sh(alpha, 'kubectl get ciliumclusterwidenetworkpolicy clan-outside-to-pods --no-headers 2>&1')[1][-80:]}")

    # (c) the cost of a timer: a create pass with nothing absent, a
    # guards-only apply, a whole-bundle apply.
    for label, cmd in [
        ("create-nothing-absent", "kubectl create -f /tmp/pg-guards.yaml 2>&1 | grep -vc AlreadyExists || true"),
        ("apply-guards", "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/pg-guards.yaml | wc -l"),
        ("apply-bundle", "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/shared/bundle.yaml | wc -l"),
    ]:
        start = time.monotonic()
        rc, out = pg_sh(beta, cmd, 120)
        pg_find(f"W3.cost.{label}", f"rc={rc} out={out[-60:]} in {round(time.monotonic() - start, 2)} s")

    # (d) two servers at once.
    beta.execute("(kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/pg-guards.yaml >/tmp/pg-b.log 2>&1; echo $? >/tmp/pg-b.rc) &")
    rc, out = pg_sh(gamma, "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/pg-guards.yaml | wc -l", 120)
    time.sleep(5)
    pg_find("W3.two-at-once", f"gamma rc={rc} lines={out}; beta rc={pg_sh(beta, 'cat /tmp/pg-b.rc')[1]}")

    # (e) two servers with different bundles (a rolling deploy): a full
    # apply from each is last-writer-wins; create-if-absent is not.
    pg_sh(beta, "sed 's/every loadBalancerSourceRanges entry must lie inside/PROBE-NEW every loadBalancerSourceRanges entry must lie inside/' /tmp/pg-guards.yaml > /tmp/pg-guards-new.yaml")
    msg = "kubectl get validatingadmissionpolicy clan-service-sources -o json | grep -c PROBE-NEW || true"
    pg_sh(beta, "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/pg-guards-new.yaml", 120)
    new_after_beta = pg_sh(alpha, msg)[1]
    pg_sh(gamma, "kubectl create -f /tmp/pg-guards.yaml", 60)
    new_after_create = pg_sh(alpha, msg)[1]
    pg_sh(gamma, "kubectl apply --server-side --force-conflicts --field-manager=clan-bootstrap -f /tmp/pg-guards.yaml", 120)
    new_after_apply = pg_sh(alpha, msg)[1]
    pg_find("W3.rolling", f"new text present after the new server's apply={new_after_beta}; after an old server's create-if-absent={new_after_create}; after an old server's full apply={new_after_apply}")

    # (f) the init server's API is away.
    rc, _ = pg_sh(alpha, f"systemctl stop {PG_UNIT}", 180)
    time.sleep(10)
    pg_find("W3.init-down.api", f"stop rc={rc}; alpha's own API: {pg_sh(alpha, 'kubectl get --raw /readyz 2>&1', 15)[1][-60:]}; from beta: {pg_sh(beta, 'kubectl get --raw /readyz 2>&1', 15)[1][-40:]}")
    pg_sh(beta, "kubectl delete validatingadmissionpolicybinding clan-service-sources", 30)
    open_after = pg_wait(beta, "kubectl create --dry-run=server -f /tmp/pg-open.yaml", 30)
    rc, out = pg_sh(gamma, "kubectl create -f /tmp/pg-guards.yaml 2>&1 | grep -v AlreadyExists | tr '\\n' ';'", 60)
    back = pg_wait(gamma, "! kubectl create --dry-run=server -f /tmp/pg-open.yaml", 30)
    pg_find("W3.init-down.restore", f"open after {open_after} s; gamma restored: {out[-160:]}; refused again after {back} s")
    pg_sh(alpha, f"systemctl start {PG_UNIT}", 420)
    took = pg_wait(beta, "kubectl wait --for=condition=Ready node/alpha --timeout=5s", 300)
    pg_find("W3.init-back", f"alpha Ready after {took} s")


def pg_rejudge(alpha, beta):
    # A Service admitted while the binding was away.
    pg_sh(alpha, "kubectl delete validatingadmissionpolicybinding clan-service-sources", 30)
    pg_wait(alpha, "kubectl create --dry-run=server -f /tmp/pg-open.yaml", 30)
    rc, out = pg_sh(alpha, "kubectl create -f /tmp/pg-open.yaml")
    pg_find("W4.admitted-while-away", f"rc={rc} {out[-120:]}")
    pg_sh(beta, "kubectl create -f /tmp/pg-guards.yaml", 60)
    back = pg_wait(beta, "! kubectl create --dry-run=server -f /tmp/pg-nodeport.yaml", 30)
    pg_find("W4.guard-back", f"after {back} s; the open Service still exists: {pg_sh(alpha, 'kubectl get svc pg-open --no-headers 2>&1')[1][-120:]}")
    script = (
        "bad=0; total=0; "
        "for item in $(kubectl get svc -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{\"\\n\"}{end}'); do "
        "ns=${item%/*}; name=${item#*/}; total=$((total+1)); "
        "if ! out=$(kubectl get svc -n $ns $name -o json | kubectl replace --dry-run=server -f - 2>&1); then bad=$((bad+1)); echo \"REFUSED $item: $(echo \"$out\" | tail -1 | cut -c1-160)\"; fi; "
        "done; echo \"judged=$total refused=$bad\""
    )
    start = time.monotonic()
    rc, out = pg_sh(beta, script, 120)
    pg_find("W4.rejudge", f"in {round(time.monotonic() - start, 2)} s: {out}")
    pg_sh(alpha, "kubectl delete svc pg-open --wait=false")

    # DP-K13: defaults by range instead of a member list.
    pg_find("W4.defaults-today", pg_sh(alpha, "kubectl get mutatingadmissionpolicy clan-service-sources -o jsonpath='{.spec.mutations[0].jsonPatch.expression}' | cut -c1-400")[1])
    pg_put(alpha, "/tmp/pg-pool.yaml", pg_service("pg-pool", ["192.168.77.0/24", "fd00:77::/64"]))
    rc, out = pg_sh(alpha, "kubectl create --dry-run=server -f /tmp/pg-pool.yaml")
    pg_find("W4.pool-range-today", f"rc={rc} {out[-200:]}")
    rc, out = pg_sh(
        alpha,
        "kubectl get validatingadmissionpolicy clan-service-sources -o json "
        "| jq --arg add \", '192.168.77.0/24', 'fd00:77::/64']\" "
        "'(.spec.variables[] | select(.name == \"allowed\") | .expression) |= sub(\"\\\\]$\"; $add) | del(.metadata.managedFields, .metadata.resourceVersion, .status)' "
        "| kubectl replace -f -",
    )
    pg_find("W4.pool-range.patch", f"rc={rc} {out[-160:]}")
    took = pg_wait(alpha, "kubectl create --dry-run=server -f /tmp/pg-pool.yaml", 30)
    pg_find("W4.pool-range.allowed", f"a Service whose ranges are the fabric pools is admitted after {took} s" if took is not None else "still refused after 30 s")
    rc, out = pg_sh(alpha, "kubectl create --dry-run=server -f /tmp/pg-open.yaml")
    pg_find("W4.pool-range.control", f"0.0.0.0/0 with the patched policy: rc={rc} {out[-120:]}")


def probe_guards():
    with subtest("probe W1: the helm controller"):
        pg_helm(alpha, gamma)
    with subtest("probe W2: the verify step"):
        pg_verify(alpha, beta, gamma)
    with subtest("probe W3: every server restores a guard"):
        pg_restore(alpha, beta, gamma)
    with subtest("probe W4: re-judge and range defaults"):
        pg_rejudge(alpha, beta)
    for m in [alpha, beta, gamma]:
        pg_find(f"aborts.{m.name}", pg_sh(m, "journalctl --no-pager -b | grep -c -E 'assertion .* failed|SIGABRT|core dumped' || true")[1])
