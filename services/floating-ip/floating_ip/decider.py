#!/usr/bin/env python3
"""floating-ip decider (PROTOTYPE, round 3, specs/floating-ip.md section 4).

    decider.py <config.json>

config.json:
  {"instance": "web", "node": "beta", "target": "102",
   "addresses": ["203.0.113.10"],
   "provider": ["python3", "/etc/floating-ip/providers.py", "hcloud"],
   "service": {"namespace": "default", "name": "web"},
   "lease": {"namespace": "kube-system", "duration": 15, "renew_deadline": 10, "tick": 2},
   "provider_timeout": 30, "verify_every": 300, "kubeconfig": "/etc/floating-ip/kubeconfig"}

Rules:
- Only the Lease holder calls `move`, and only within renew_deadline of
  its last successful renew (self-fencing: a holder that lost the API
  never acts on a stale view).
- A candidate takes the Lease only when it is healthy (node Ready and a
  ready local endpoint of the Service) and the Lease is free or expired
  (hysteresis = the lease duration). A holder that turns unhealthy
  releases the Lease.
- The provider is the truth: read `holder` at takeover, then every
  verify_every seconds; `move` only when it differs from our target.
- Fail static: a provider or API error never releases the address;
  retries back off up to 30 s.
- Debounce (round 3, run Q5): a holder releases only after its backend
  has been unhealthy for `release_after` seconds (a DaemonSet rollout
  must not move the address); a candidate takes the Lease only after
  being healthy for `healthy_for` seconds.
- The incumbent first (run Q5): the holder records where the provider
  points (`floating-ip.clan.lol/placed-on`). A lease that EXPIRED (not
  released) goes at once to that node. Another candidate waits
  `takeover_grace` seconds more ONLY when its own API reads failed in the
  window (an API outage, run Q6); when it read the lease all along and
  saw the renewals stop, the holder died and it takes over at once.
"""

import datetime
import json
import os
import subprocess
import sys
import time

CFG = json.load(open(sys.argv[1], encoding="utf-8"))
LEASE = f"floating-ip-{CFG['instance']}"
NS = CFG["lease"]["namespace"]
ME = CFG["node"]


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} {ME} {msg}", flush=True)


def kubectl(*args, stdin=None, timeout=8):
    env = dict(os.environ, KUBECONFIG=CFG["kubeconfig"])
    proc = subprocess.run(["kubectl", "--request-timeout=5s", *args], input=stdin, capture_output=True, text=True,
                          env=env, timeout=timeout)
    return proc.returncode, proc.stdout, proc.stderr


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def stamp(t):
    return t.strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def parse(s):
    return datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc)


def healthy():
    rc, out, _ = kubectl("get", "node", ME, "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}")
    if rc != 0 or out.strip() != "True":
        return False, f"node not Ready ({out.strip() or rc})"
    svc = CFG["service"]
    rc, out, _ = kubectl("-n", svc["namespace"], "get", "endpointslices", "-l", f"kubernetes.io/service-name={svc['name']}", "-o", "json")
    if rc != 0:
        return False, "endpointslices unreadable"
    for item in json.loads(out).get("items", []):
        for ep in item.get("endpoints") or []:
            if ep.get("nodeName") == ME and (ep.get("conditions") or {}).get("ready"):
                return True, "ok"
    return False, "no ready local endpoint"


def read_lease():
    rc, out, err = kubectl("-n", NS, "get", "lease", LEASE, "-o", "json")
    if rc != 0:
        if "NotFound" in err:
            return None, None
        raise RuntimeError(f"lease unreadable: {err.strip()[:120]}")
    obj = json.loads(out)
    return obj, obj["metadata"]["resourceVersion"]


PLACED = "floating-ip.clan.lol/placed-on"


def write_lease(obj, holder, placed=None):
    if placed is not None:
        obj.setdefault("metadata", {}).setdefault("annotations", {})[PLACED] = placed
    spec = obj.setdefault("spec", {})
    if holder and spec.get("holderIdentity") != holder:
        spec["acquireTime"] = stamp(now())
    spec["holderIdentity"] = holder
    spec["leaseDurationSeconds"] = CFG["lease"]["duration"]
    spec["renewTime"] = stamp(now())
    verb = "replace" if obj.get("metadata", {}).get("resourceVersion") else "create"
    rc, _, err = kubectl(verb, "-f", "-", stdin=json.dumps(obj))
    return rc == 0, err.strip()[:160]


def provider(*args):
    cmd = CFG["provider"] + list(args)
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=CFG["provider_timeout"])
    except subprocess.TimeoutExpired:
        return 75, "", "timeout"
    return proc.returncode, proc.stdout.strip(), proc.stderr.strip()[:200]


def main():
    tick = CFG["lease"]["tick"]
    release_after = CFG.get("release_after", 10)
    healthy_for = CFG.get("healthy_for", 4)
    takeover_grace = CFG.get("takeover_grace", 60)
    last_read_fail = 0.0
    holding = False
    last_renew = 0.0
    verified = {}
    backoff = 0
    next_try = 0.0
    bad_since = None
    good_since = None
    placed_me = False
    log(f"start: target {CFG['target']} addresses {CFG['addresses']} (release after {release_after} s, healthy for {healthy_for} s, takeover grace {takeover_grace} s)")
    while True:
        time.sleep(tick)
        try:
            ok, why = healthy()
        except Exception as error:
            ok, why = False, f"health check failed: {error}"
        t = time.time()
        if ok:
            bad_since = None
            good_since = good_since or t
        else:
            good_since = None
            bad_since = bad_since or t
        try:
            lease, rv = read_lease()
        except Exception as error:
            last_read_fail = t
            if holding and t - last_renew > CFG["lease"]["renew_deadline"]:
                holding = False
                log(f"self-fence: cannot renew for {CFG['lease']['renew_deadline']} s ({error})")
            continue
        spec = (lease or {}).get("spec", {})
        holder = spec.get("holderIdentity")
        renew = spec.get("renewTime")
        age = None if renew is None else (now() - parse(renew)).total_seconds()
        expired = age is None or age > CFG["lease"]["duration"]
        placed = ((lease or {}).get("metadata", {}).get("annotations") or {}).get(PLACED)
        if holder == ME:
            if not ok and t - bad_since >= release_after:
                good, err = write_lease(lease, "")
                holding = False
                placed_me = False
                log(f"release: {why} for {round(t - bad_since)} s (written: {good} {err})")
                continue
            if not ok:
                log(f"unhealthy ({why}) for {round(t - bad_since)} s: holding on")
            good, err = write_lease(lease, ME, ME if placed_me else None)
            if good:
                last_renew = t
                if not holding:
                    log("holding (renewed)")
                holding = True
            else:
                log(f"renew failed: {err}")
                if t - last_renew > CFG["lease"]["renew_deadline"]:
                    holding = False
                    log(f"self-fence: renew failed: {err}")
                    continue
        elif ok and t - good_since >= healthy_for and (not holder or expired):
            outage = t - last_read_fail <= CFG["lease"]["duration"] + takeover_grace
            if holder and placed != ME and outage and age is not None and age <= CFG["lease"]["duration"] + takeover_grace:
                continue
            obj = lease or {"apiVersion": "coordination.k8s.io/v1", "kind": "Lease", "metadata": {"name": LEASE, "namespace": NS}}
            prev = holder or "-"
            # the provider may still point elsewhere: clear the record until we verify or move (run Q7)
            good, err = write_lease(obj, ME, "")
            if good:
                holding = True
                last_renew = t
                verified = {}
                placed_me = False
                log(f"acquired lease (previous holder {prev}, expired {expired}, placed on {placed or '-'})")
            else:
                log(f"acquire lost the race: {err}")
            continue
        else:
            if holding:
                log(f"not the holder any more (holder {holder})")
            holding = False
            continue
        # the holder: make the provider point at us
        if not holding or time.time() - last_renew > CFG["lease"]["renew_deadline"] or time.time() < next_try:
            continue
        for addr in CFG["addresses"]:
            if time.time() - verified.get(addr, 0) < CFG["verify_every"]:
                continue
            rc, out, err = provider("holder", addr)
            if rc != 0:
                backoff = min(30, max(2, backoff * 2))
                next_try = time.time() + backoff
                log(f"provider holder {addr}: rc {rc} {err} (retry in {backoff} s; the address stays)")
                break
            current = json.loads(out).get("target")
            if current == CFG["target"]:
                verified[addr] = time.time()
                backoff = 0
                placed_me = True
                continue
            if time.time() - last_renew > CFG["lease"]["renew_deadline"]:
                break
            rc, _, err = provider("move", addr, CFG["target"])
            if rc == 0:
                verified[addr] = time.time()
                backoff = 0
                placed_me = True
                log(f"moved {addr}: {current} -> {CFG['target']}")
            else:
                backoff = min(30, max(2, backoff * 2))
                next_try = time.time() + backoff
                log(f"provider move {addr}: rc {rc} {err} (retry in {backoff} s; the address stays)")
                break


if __name__ == "__main__":
    main()
