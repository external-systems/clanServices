"""floating-ip decider (specs/floating-ip.md section 4).

    floating-ip-decider <config.json>

config.json:
  {"instance": "web", "node": "beta", "target": "102",
   "addresses": ["203.0.113.10"],
   "entry": "web", "entry_prefixes": ["203.0.113.10/32"],
   "provider": ["/nix/store/...-floating-ip-hcloud/bin/floating-ip-hcloud"],
   "hold": ["edge-entry", "hold", "web"], "release": ["edge-entry", "release", "web"],
   "lease": {"namespace": "kube-system", "name": "floating-ip-web",  # a ConfigMap
             "duration": 15, "renew_deadline": 10, "tick": 2},
   "provider_timeout": 30, "verify_every": 300, "kubeconfig": "/path",
   "release_after": 10, "healthy_for": 4, "takeover_grace": 60}

Every key is written by the service: none has a default here.

Rules:
- Only the Lease holder calls `move`, and only within renew_deadline of
  its last successful renew (self-fencing: a holder that lost the API
  never acts on a stale view).
- A candidate takes the Lease only when it is healthy (its node is Ready
  and the entry has at least one path in the border's edge table) and
  the Lease is free or expired. A holder that turns unhealthy releases
  the Lease.
- The provider is the truth: read `holder` at takeover, then every
  verify_every seconds; `move` only when it differs from our target.
- Fail static: a provider or API error never moves the address; retries
  back off up to 30 s.
- Debounce: a holder releases only after it has been unhealthy for
  `release_after` seconds; a candidate takes the Lease only after being
  healthy for `healthy_for` seconds.
- The incumbent first: the holder records where the provider points
  (`placedOn` in the lock). A lease that EXPIRED (not
  released) goes at once to a candidate that read it all along; a
  candidate whose own API reads failed in the window waits
  `takeover_grace` seconds more (an API outage moves nothing).
- The entry's anchor follows the provider (specs/edge-ecmp.md section 5):
  this border holds the entry (`hold`) while the provider points at it,
  and releases it once the Lease says the provider points elsewhere. A
  border that cannot read the Lease asks the provider itself, at most
  every FENCED_CHECK_EVERY seconds, and stays put when nobody answers.
"""

import datetime
import ipaddress
import json
import os
import subprocess
import sys
import time

with open(sys.argv[1], encoding="utf-8") as handle:
    CFG = json.load(handle)
LEASE = CFG["lease"]["name"]
NS = CFG["lease"]["namespace"]
ME = CFG["node"]
PREFIXES = [ipaddress.ip_network(prefix, strict=False) for prefix in CFG["entry_prefixes"]]
# The edge service's VRF: its name is fixed (services/edge).
VRF = "edge"
# A fenced border asks the provider at most this often (seconds).
FENCED_CHECK_EVERY = 60


def log(msg):
    print(f"{ME} {msg}", flush=True)


def run(cmd, stdin=None, timeout=8, env=None):
    try:
        proc = subprocess.run(cmd, input=stdin, capture_output=True, text=True, env=env, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 75, "", "timeout"
    except OSError as error:
        return 127, "", str(error)
    return proc.returncode, proc.stdout, proc.stderr


def kubectl(*args, stdin=None):
    env = dict(os.environ, KUBECONFIG=CFG["kubeconfig"])
    return run(["kubectl", "--request-timeout=5s", *args], stdin=stdin, env=env)


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def stamp(when):
    return when.strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def parse(text):
    return datetime.datetime.strptime(text, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.timezone.utc)


def entry_paths():
    """How many routes FRR holds for the entry in the border's edge
    table: a backend somewhere announces an address of it. FRR is asked,
    not the kernel: zebra leaves its routes in the kernel while it is
    stopped, and a border whose routing daemon is down delivers nothing
    new."""
    found = 0
    for family in ("ip", "ipv6"):
        code, out, _ = run(["vtysh", "-c", f"show {family} route vrf {VRF} bgp json"])
        if code != 0:
            return 0
        try:
            routes = json.loads(out or "{}")
        except ValueError:
            return 0
        for dst in routes:
            try:
                network = ipaddress.ip_network(dst, strict=False)
            except ValueError:
                continue
            if any(network.version == prefix.version and network.subnet_of(prefix) for prefix in PREFIXES):
                found += 1
    return found


def healthy():
    code, out, _ = kubectl("get", "node", ME, "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}")
    if code != 0 or out.strip() != "True":
        return False, f"node not Ready ({out.strip() or code})"
    if entry_paths() == 0:
        return False, "no backend announces the entry to this border"
    return True, "ok"


def read_lease():
    """The lock: a ConfigMap whose data holds a Lease's fields. A node's
    own identity may not write a Lease outside `kube-node-lease` (the
    NodeRestriction admission plugin), whatever RBAC says; a ConfigMap
    it may, with a Role that names exactly this one."""
    code, out, err = kubectl("-n", NS, "get", "configmap", LEASE, "-o", "json")
    if code != 0:
        raise RuntimeError(f"lock unreadable: {err.strip()[:120]}")
    return json.loads(out)


def write_lease(obj, holder, placed=None):
    data = obj.get("data") or {}
    if placed is not None:
        data["placedOn"] = placed
    if holder and data.get("holderIdentity") != holder:
        data["acquireTime"] = stamp(now())
        data["leaseTransitions"] = str(int(data.get("leaseTransitions") or 0) + 1)
    data["holderIdentity"] = holder
    data["leaseDurationSeconds"] = str(CFG["lease"]["duration"])
    data["renewTime"] = stamp(now())
    obj["data"] = data
    # `replace` carries the resourceVersion: a second writer loses
    code, _, err = kubectl("replace", "-f", "-", stdin=json.dumps(obj))
    return code == 0, err.strip()[:160]


def provider(*args):
    code, out, err = run(CFG["provider"] + list(args), timeout=CFG["provider_timeout"])
    return code, out.strip(), err.strip()[:200]


class Anchor:
    """Whether this border announces the entry."""

    def __init__(self):
        self.held = None

    def hold(self, why):
        if self.held is not True:
            code, _, err = run(CFG["hold"])
            log(f"hold the entry ({why}): rc {code} {err.strip()[:120]}")
            if code == 0:
                self.held = True

    def release(self, why):
        if self.held is not False:
            code, _, err = run(CFG["release"])
            log(f"release the entry ({why}): rc {code} {err.strip()[:120]}")
            if code == 0:
                self.held = False


def main():
    lease_cfg = CFG["lease"]
    tick = lease_cfg["tick"]
    release_after = CFG["release_after"]
    healthy_for = CFG["healthy_for"]
    takeover_grace = CFG["takeover_grace"]
    anchor = Anchor()
    last_read_fail = 0.0
    last_fenced_check = 0.0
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
        except (OSError, ValueError) as error:
            ok, why = False, f"health check failed: {error}"
        t = time.time()
        if ok:
            bad_since = None
            good_since = good_since or t
        else:
            good_since = None
            bad_since = bad_since or t
        try:
            lease = read_lease()
        except (RuntimeError, ValueError) as error:
            last_read_fail = t
            if holding and t - last_renew > lease_cfg["renew_deadline"]:
                holding = False
                log(f"self-fence: cannot renew for {lease_cfg['renew_deadline']} s ({error})")
            # Cut off from the cluster: the provider says whether the
            # address is still ours. Nobody answers: stay put.
            if not holding and anchor.held is not False and t - last_fenced_check >= FENCED_CHECK_EVERY:
                last_fenced_check = t
                code, out, _ = provider("holder", CFG["addresses"][0])
                if code == 0 and json.loads(out).get("target") != CFG["target"]:
                    anchor.release("the provider points elsewhere")
            continue
        spec = lease.get("data") or {}
        holder = spec.get("holderIdentity") or None
        renew = spec.get("renewTime")
        age = None if renew is None else (now() - parse(renew)).total_seconds()
        expired = age is None or age > lease_cfg["duration"]
        placed = spec.get("placedOn")
        if holder == ME:
            if not ok and t - bad_since >= release_after:
                good, err = write_lease(lease, "")
                holding = False
                placed_me = False
                log(f"release the lease: {why} for {round(t - bad_since)} s (written: {good} {err})")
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
                if t - last_renew > lease_cfg["renew_deadline"]:
                    holding = False
                    log(f"self-fence: renew failed: {err}")
                    continue
        elif ok and t - good_since >= healthy_for and (not holder or expired):
            outage = t - last_read_fail <= lease_cfg["duration"] + takeover_grace
            if holder and placed != ME and outage and age is not None and age <= lease_cfg["duration"] + takeover_grace:
                continue
            prev = holder or "-"
            # the provider may still point elsewhere: clear the record
            # until we verify or move
            good, err = write_lease(lease, ME, "")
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
            if placed and placed != ME:
                anchor.release(f"the provider points at {placed}")
            continue
        # the holder: make the provider point at us
        if not holding or time.time() - last_renew > lease_cfg["renew_deadline"] or time.time() < next_try:
            continue
        for addr in CFG["addresses"]:
            if time.time() - verified.get(addr, 0) < CFG["verify_every"]:
                continue
            code, out, err = provider("holder", addr)
            if code != 0:
                backoff = min(30, max(2, backoff * 2))
                next_try = time.time() + backoff
                log(f"provider holder {addr}: rc {code} {err} (retry in {backoff} s; the address stays)")
                break
            current = json.loads(out).get("target")
            if current == CFG["target"]:
                verified[addr] = time.time()
                backoff = 0
                placed_me = True
                anchor.hold("the provider points here")
                continue
            if time.time() - last_renew > lease_cfg["renew_deadline"]:
                break
            # ready before the first packet arrives
            anchor.hold("about to move the address here")
            code, _, err = provider("move", addr, CFG["target"])
            if code == 0:
                verified[addr] = time.time()
                backoff = 0
                placed_me = True
                log(f"moved {addr}: {current} -> {CFG['target']}")
            else:
                backoff = min(30, max(2, backoff * 2))
                next_try = time.time() + backoff
                anchor.release("the move failed: the provider points elsewhere")
                log(f"provider move {addr}: rc {code} {err} (retry in {backoff} s; the address stays)")
                break


if __name__ == "__main__":
    main()
