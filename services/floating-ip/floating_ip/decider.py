"""floating-ip decider (specs/floating-ip.md section 4).

    floating-ip-decider <config.json>

config.json:
  {"instance": "web", "node": "beta", "target": "102",
   "addresses": ["203.0.113.10"],
   "entry": "web", "entry_prefixes": ["203.0.113.10/32"],
   "anchors": ["10.251.3.7", "fd00:251::3:7"],
   "provider": ["/nix/store/...-floating-ip-hcloud/bin/floating-ip-hcloud"],
   "hold": ["edge-entry", "hold", "web"], "release": ["edge-entry", "release", "web"],
   "lease": {"namespace": "kube-system", "name": "floating-ip-web",  # a ConfigMap
             "duration": 15, "renew_deadline": 10, "tick": 2},
   "provider_timeout": 30, "verify_every": 300, "kubeconfig": "/path",
   "release_after": 10, "healthy_for": 4, "takeover_grace": 60}

Every key is written by the service: none has a default here. `anchors`
is only logged: it is in the file so that a deploy that moves the
entry's anchor restarts the decider.

Rules:
- Only the Lease holder calls `move`, and only within renew_deadline of
  its last successful renew (self-fencing: a holder that lost the API
  never acts on a stale view). An unhealthy holder never moves.
- A candidate takes the Lease only when it is healthy (its node is Ready
  and the entry has at least one path in the border's edge table) and
  the Lease is free or expired. A holder that turns unhealthy releases
  the Lease.
- Clocks: every interval is measured on this machine's monotonic clock.
  A Lease is expired when THIS candidate has seen no change of it
  (resource version, holder, renew time) for `duration` seconds; the
  holder's own timestamps are never compared with our clock.
- The provider is the truth: read `holder` at takeover, then every
  verify_every seconds; `move` only when it differs from our target.
- Fail static: a provider or API error (also an answer that is no
  `{"target": ...}` object) never moves the address; retries back off
  up to 30 s.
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
  held anchor is put back every tick (`hold` is idempotent and also
  removes stale anchors). A failed move releases the entry only when no
  address of the instance points here. A border that cannot read the
  Lease asks the provider itself, at most every FENCED_CHECK_EVERY
  seconds, and stays put when nobody answers.
"""

import datetime
import ipaddress
import json
import os
import subprocess
import sys
import time

# The edge service's VRF: its name is fixed (services/edge).
VRF = "edge"
# A fenced border asks the provider at most this often (seconds).
FENCED_CHECK_EVERY = 60
# The longest wait between two provider retries (seconds).
MAX_BACKOFF = 30
# Seconds the provider keeps back from its timeout for its own exit.
DEADLINE_MARGIN = 3


def run(cmd, stdin=None, timeout=8, env=None):
    try:
        proc = subprocess.run(cmd, input=stdin, capture_output=True, text=True, env=env, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 75, "", "timeout"
    except OSError as error:
        return 127, "", str(error)
    return proc.returncode, proc.stdout, proc.stderr


def stamp(when):
    return when.strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def parse_target(out):
    """A provider's `holder` answer: (True, target or None), or (False,
    why) when it is no `{"target": ...}` object."""
    try:
        answer = json.loads(out)
    except ValueError:
        return False, f"not JSON: {out[:80]!r}"
    if not isinstance(answer, dict) or "target" not in answer:
        return False, f"no 'target' object: {out[:80]!r}"
    target = answer["target"]
    if target is None:
        return True, None
    if isinstance(target, bool) or not isinstance(target, (str, int)):
        return False, f"bad target: {out[:80]!r}"
    return True, str(target)


def since(start, now):
    """Seconds from `start` to `now`; never (None) is infinitely long ago."""
    return float("inf") if start is None else now - start


class System:
    """The decider's outside world: the clock, the cluster, FRR, the
    provider and the anchor. The unit test replaces it."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.prefixes = [ipaddress.ip_network(prefix, strict=False) for prefix in cfg["entry_prefixes"]]

    def clock(self):
        return time.monotonic()

    def log(self, msg):
        print(f"{self.cfg['node']} {msg}", flush=True)

    def kubectl(self, *args, stdin=None):
        env = dict(os.environ, KUBECONFIG=self.cfg["kubeconfig"])
        return run(["kubectl", "--request-timeout=5s", *args], stdin=stdin, env=env)

    def entry_paths(self):
        """How many routes FRR holds for the entry in the border's edge
        table: a backend somewhere announces an address of it. FRR is
        asked, not the kernel: zebra leaves its routes in the kernel while
        it is stopped, and a border whose routing daemon is down delivers
        nothing new."""
        found = 0
        for family in ("ip", "ipv6"):
            code, out, _ = run(["vtysh", "-c", f"show {family} route vrf {VRF} bgp json"])
            if code != 0:
                return 0
            try:
                routes = json.loads(out or "{}")
            except ValueError:
                return 0
            if not isinstance(routes, dict):
                return 0
            for dst in routes:
                try:
                    network = ipaddress.ip_network(dst, strict=False)
                except ValueError:
                    continue
                if any(network.version == prefix.version and network.subnet_of(prefix) for prefix in self.prefixes):
                    found += 1
        return found

    def healthy(self):
        code, out, _ = self.kubectl("get", "node", self.cfg["node"], "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}")
        if code != 0 or out.strip() != "True":
            return False, f"node not Ready ({out.strip() or code})"
        if self.entry_paths() == 0:
            return False, "no backend announces the entry to this border"
        return True, "ok"

    def read_lease(self):
        """The lock: a ConfigMap whose data holds a Lease's fields. A
        node's own identity may not write a Lease outside
        `kube-node-lease` (the NodeRestriction admission plugin), whatever
        RBAC says; a ConfigMap it may, with a Role that names exactly
        this one."""
        lease = self.cfg["lease"]
        code, out, err = self.kubectl("-n", lease["namespace"], "get", "configmap", lease["name"], "-o", "json")
        if code != 0:
            raise RuntimeError(f"lock unreadable: {err.strip()[:120]}")
        obj = json.loads(out)
        if not isinstance(obj, dict):
            raise RuntimeError("lock unreadable: not an object")
        return obj

    def write_lease(self, obj, holder, placed=None):
        # The written times are for people and for `kubectl get`: no
        # candidate compares them with its own clock.
        data = obj.get("data") or {}
        wall = datetime.datetime.now(datetime.timezone.utc)
        if placed is not None:
            data["placedOn"] = placed
        if holder and data.get("holderIdentity") != holder:
            data["acquireTime"] = stamp(wall)
            data["leaseTransitions"] = str(int(data.get("leaseTransitions") or 0) + 1)
        data["holderIdentity"] = holder
        data["leaseDurationSeconds"] = str(self.cfg["lease"]["duration"])
        data["renewTime"] = stamp(wall)
        obj["data"] = data
        # `replace` carries the resourceVersion: a second writer loses
        code, _, err = self.kubectl("replace", "-f", "-", stdin=json.dumps(obj))
        return code == 0, err.strip()[:160]

    def provider(self, *args):
        # The provider's own deadline is below the time it is killed at:
        # a built-in provider stops waiting on its own (hcloud's action)
        timeout = self.cfg["provider_timeout"]
        env = dict(os.environ, FLOATING_IP_DEADLINE=str(max(1, timeout - DEADLINE_MARGIN)))
        code, out, err = run(self.cfg["provider"] + list(args), timeout=timeout, env=env)
        return code, out.strip(), err.strip()[:200]

    def anchor(self, action):
        code, _, err = run(self.cfg[action])
        return code, err.strip()[:120]


class Anchor:
    """Whether this border announces the entry. `held` is the intent: a
    held anchor is put back every tick (something else may have taken it
    off: a recreated link, a deploy that moved it)."""

    def __init__(self, system):
        self.sys = system
        self.held = None
        self.done_this_tick = False

    def hold(self, why):
        code, err = self.sys.anchor("hold")
        self.done_this_tick = True
        if code == 0:
            if self.held is not True:
                self.sys.log(f"hold the entry ({why})")
            self.held = True
        else:
            self.sys.log(f"hold the entry ({why}) failed: rc {code} {err}")

    def release(self, why):
        if self.held is not False:
            code, err = self.sys.anchor("release")
            self.sys.log(f"release the entry ({why}): rc {code} {err}")
            if code == 0:
                self.held = False

    def reassert(self):
        if self.held is True and not self.done_this_tick:
            self.hold("re-assert")


class Decider:
    def __init__(self, cfg, system):
        self.cfg = cfg
        self.sys = system
        lease = cfg["lease"]
        self.duration = lease["duration"]
        self.renew_deadline = lease["renew_deadline"]
        self.release_after = cfg["release_after"]
        self.healthy_for = cfg["healthy_for"]
        self.takeover_grace = cfg["takeover_grace"]
        self.verify_every = cfg["verify_every"]
        self.me = cfg["node"]
        self.target = cfg["target"]
        self.anchor = Anchor(system)
        self.last_read_fail = None
        self.last_fenced_check = None
        self.holding = False
        self.last_renew = None
        self.verified = {}
        self.backoff = 0
        self.next_try = None
        self.bad_since = None
        self.good_since = None
        # the addresses of the instance known to point here (holder only)
        self.here = set()
        # the Lease as last seen, and when (our clock) it last changed
        self.seen = None
        self.observed_at = None

    def log(self, msg):
        self.sys.log(msg)

    def fail(self, msg):
        self.backoff = min(MAX_BACKOFF, max(2, self.backoff * 2))
        self.next_try = self.sys.clock() + self.backoff
        self.log(f"{msg} (retry in {self.backoff} s; the address stays)")

    def tick(self):
        self.anchor.done_this_tick = False
        try:
            self.decide()
        finally:
            self.anchor.reassert()

    def fenced(self, t, error):
        """The lock cannot be read: self-fence, and ask the provider
        whether the address is still ours. Nobody answers: stay put."""
        self.last_read_fail = t
        if self.holding and since(self.last_renew, t) > self.renew_deadline:
            self.holding = False
            self.log(f"self-fence: cannot renew for {self.renew_deadline} s ({error})")
        if self.holding or self.anchor.held is False or since(self.last_fenced_check, t) < FENCED_CHECK_EVERY:
            return
        self.last_fenced_check = t
        for addr in self.cfg["addresses"]:
            code, out, err = self.sys.provider("holder", addr)
            good, current = parse_target(out) if code == 0 else (False, f"rc {code} {err}")
            if not good:
                self.log(f"fenced: provider holder {addr}: {current}; the entry stays")
                return
            if current == self.target:
                return
        self.anchor.release("the provider points elsewhere")

    def decide(self):
        t = self.sys.clock()
        try:
            ok, why = self.sys.healthy()
        except (OSError, ValueError) as error:
            ok, why = False, f"health check failed: {error}"
        if ok:
            self.bad_since = None
            self.good_since = t if self.good_since is None else self.good_since
        else:
            self.good_since = None
            self.bad_since = t if self.bad_since is None else self.bad_since
        try:
            lease = self.sys.read_lease()
        except (RuntimeError, ValueError) as error:
            self.fenced(t, error)
            return
        spec = lease.get("data") or {}
        meta = lease.get("metadata") or {}
        holder = spec.get("holderIdentity") or None
        renew = spec.get("renewTime")
        # expiry on local observation: when did WE last see it change
        mark = (meta.get("resourceVersion"), holder, renew)
        if mark != self.seen:
            self.seen = mark
            self.observed_at = t
        age = t - self.observed_at
        expired = renew is None or age > self.duration
        placed = spec.get("placedOn")
        if holder == self.me:
            if not ok and t - self.bad_since >= self.release_after:
                good, err = self.sys.write_lease(lease, "")
                self.holding = False
                self.here = set()
                self.log(f"release the lease: {why} for {round(t - self.bad_since)} s (written: {good} {err})")
                return
            if not ok:
                self.log(f"unhealthy ({why}) for {round(t - self.bad_since)} s: holding on")
            good, err = self.sys.write_lease(lease, self.me, self.me if self.here else None)
            if good:
                self.last_renew = t
                if not self.holding:
                    self.log("holding (renewed)")
                self.holding = True
            else:
                self.log(f"renew failed: {err}")
                if since(self.last_renew, t) > self.renew_deadline:
                    self.holding = False
                    self.log(f"self-fence: renew failed: {err}")
                    return
            if not ok:
                # DP-K22: an unhealthy holder never moves the address to
                # itself (it keeps the Lease only to ride out a blip)
                return
        elif ok and t - self.good_since >= self.healthy_for and (not holder or expired):
            outage = since(self.last_read_fail, t) <= self.duration + self.takeover_grace
            if holder and placed != self.me and outage and age <= self.duration + self.takeover_grace:
                return
            prev = holder or "-"
            # the provider may still point elsewhere: clear the record
            # until we verify or move
            good, err = self.sys.write_lease(lease, self.me, "")
            if good:
                self.holding = True
                self.last_renew = t
                self.verified = {}
                self.here = set()
                self.log(f"acquired lease (previous holder {prev}, expired {expired}, placed on {placed or '-'})")
            else:
                self.log(f"acquire lost the race: {err}")
            return
        else:
            if self.holding:
                self.log(f"not the holder any more (holder {holder})")
            self.holding = False
            self.here = set()
            if placed and placed != self.me:
                self.anchor.release(f"the provider points at {placed}")
            return
        self.place()

    def place(self):
        """The holder: make the provider point at us."""
        now = self.sys.clock()
        if not self.holding or since(self.last_renew, now) > self.renew_deadline or (self.next_try is not None and now < self.next_try):
            return
        for addr in self.cfg["addresses"]:
            if since(self.verified.get(addr), self.sys.clock()) < self.verify_every:
                continue
            code, out, err = self.sys.provider("holder", addr)
            good, current = parse_target(out) if code == 0 else (False, f"rc {code} {err}")
            if not good:
                self.fail(f"provider holder {addr}: {current}")
                return
            if current == self.target:
                self.verified[addr] = self.sys.clock()
                self.backoff = 0
                self.here.add(addr)
                self.anchor.hold("the provider points here")
                continue
            self.here.discard(addr)
            if since(self.last_renew, self.sys.clock()) > self.renew_deadline:
                return
            # ready before the first packet arrives
            self.anchor.hold("about to move the address here")
            code, _, err = self.sys.provider("move", addr, self.target)
            if code == 0:
                self.verified[addr] = self.sys.clock()
                self.backoff = 0
                self.here.add(addr)
                self.log(f"moved {addr}: {current} -> {self.target}")
                continue
            self.fail(f"provider move {addr}: rc {code} {err}")
            # another address of the instance still points here: its
            # replies need the anchor
            if not self.here:
                self.anchor.release("the move failed and no address of the instance points here")
            return


def main():
    with open(sys.argv[1], encoding="utf-8") as handle:
        cfg = json.load(handle)
    system = System(cfg)
    decider = Decider(cfg, system)
    system.log(
        f"start: target {cfg['target']} addresses {cfg['addresses']} anchors {cfg.get('anchors')} "
        f"(release after {cfg['release_after']} s, healthy for {cfg['healthy_for']} s, takeover grace {cfg['takeover_grace']} s)"
    )
    while True:
        time.sleep(cfg["lease"]["tick"])
        decider.tick()


if __name__ == "__main__":
    main()
