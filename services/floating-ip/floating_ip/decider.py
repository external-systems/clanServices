"""floating-ip decider (specs/floating-ip.md section 4).

    floating-ip-decider <config.json>

config.json:
  {"instance": "web", "node": "beta", "target": "102", "target_url": null,
   "addresses": ["203.0.113.10"],
   "entry": "web", "entry_kind": "ecmp", "entry_prefixes": ["203.0.113.10/32"],
   "anchors": ["10.251.3.7", "fd00:251::3:7"],
   "uplink": "up0", "gateways": ["203.0.113.1"],
   "provider": {"command": ["/nix/store/...-floating-ip-hcloud/bin/floating-ip-hcloud"],
                "timeout": 30, "reads_per_hour": 600, "moves_per_hour": 60},
   "hold": ["edge-entry", "hold", "web"], "stage": ["edge-entry", "stage", "web"],
   "release": ["edge-entry", "release", "web"], "yield": [["edge-entry", "yield", "web"]],
   "lease": {"namespace": "kube-system", "name": "floating-ip-web",  # a ConfigMap
             "duration": 15, "renew_deadline": 10, "tick": 2},
   "verify_every": 300,
   "kube_credentials": {"kubeconfig": "kubeconfig", "client-certificate": "kube-cert",
                        "client-key": "kube-key", "certificate-authority": "kube-ca"},
   "release_after": 10, "healthy_for": 4, "takeover_grace": 60,
   "local_health": [["http://127.0.0.1:18090/ping"]], "serve_grace": 60,
   "leaving": "/run/floating-ip-web-leaving", "metrics": "/run/floating-ip-web/metrics.prom",
   "primary": {"name": "gate", "target": "103", "health": [["http://10.0.0.21:18090/ping"]],
               "votes": {"beta": "floating-ip-web-vote-beta"}, "quorum": 2,
               "down_after": 6, "return_auto": true, "return_after": 600}}

Every key is written by the service: none has a default here. `anchors`
is only logged: it is in the file so that a deploy that moves the
entry's anchor restarts the decider. `kube_credentials` names the files
of $CREDENTIALS_DIRECTORY kubectl reads (each a flag of that name).
The provider's budget is this candidate's share of the instance's.
`target` may be null: the decider then asks `target_url` (the provider's
metadata service, which answers a server with its own id) once at its
start, TARGET_TRIES times. Nobody answers with a name: it logs why and
exits (systemd starts it again), and moves nothing.

A primary (section 11 of the spec; D219): a machine outside the cluster
that has the address while it is well. The candidates are its standbys.
- Every candidate asks the primary's health address itself and writes
  what it sees into a ConfigMap of its own (its vote).
- The lock's `serving` says who should have the address: `primary` or
  `standby`. Only the holder changes it, and before it acts on it.
- primary -> standby: `quorum` fresh votes saw it down for `down_after`
  seconds. standby -> primary: as many saw it up for `return_after`
  seconds, unless `return_auto` is off.
- `request` in the lock is the operator's: `standby` moves now and stays,
  `primary` moves back as soon as `quorum` votes see it up.
- A health list has one entry per front that moves: the addresses it may
  answer at. All fronts must answer, each at one of its addresses.
- A vote is fresh when this candidate saw it change within VOTE_FRESH
  seconds of its own clock.
- A holder that serves asks its own `local_health` too, `serve_grace`
  seconds after it began.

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
- Health: the node is Ready, FRR is not drained (`bgp graceful-shutdown`
  in its running config), the provider's gateway on the uplink has a
  neighbour entry, and the entry has a path in the border's edge table.
  With `entry_kind` "local" (the holder serves the entry with its own
  pods, no FRR runs for it) FRR is not asked: the node is Ready and the
  gateway answers. Whether a pod of the entry's Service is ready on the
  node is not part of it.
- The provider is the truth: read `holder` at takeover, then every
  verify_every seconds; `move` only when it differs from our target.
  One extra read at provider timeout + RECHECK_MARGIN after acquiring
  and after each move: an older holder's move that was still running
  may land after ours.
- Fail static: a provider or API error (also an answer that is no
  `{"target": ...}` object) never moves the address; retries back off
  up to the provider's timeout (at least 30 s).
- Rate limit: provider reads and moves each have an hourly budget (a
  sliding hour); a call over it is not made, and the address stays.
- Debounce: a holder releases only after it has been unhealthy for
  `release_after` seconds; a candidate takes the Lease only after being
  healthy for `healthy_for` seconds.
- A machine that shuts down (the file `leaving`, written by the unit that
  keeps the shutdown waiting) releases at once and takes nothing: that
  is no flap (D247).
- After every tick the decider writes `metrics`: whether this candidate
  is healthy and whether it holds the lock. Nobody holding it is an
  alert: every candidate looks bad and the address stays (D247).
- The incumbent first: the holder records where the provider points
  (`placedOn` in the lock). A lease that EXPIRED (not
  released) goes at once to a candidate that read it all along; a
  candidate whose own API reads failed in the window waits
  `takeover_grace` seconds more (an API outage moves nothing).
- The entry's anchor follows the provider (specs/edge-ecmp.md section 5):
  this border holds the entry (`hold`) while the provider points at it,
  and releases it once the Lease says the provider points elsewhere.
  Before its own move it STAGES the anchor (`stage`: announced with a
  longer AS path, so while the old holder still announces it every reply
  goes there, where the provider still routes the entry) and holds it
  plainly once the provider confirmed. The anchor's state is put back
  every tick (`hold` and `stage` are idempotent and remove stale
  anchors). A failed move releases the entry only when no address of
  the instance points here. A border that cannot read the Lease asks the
  provider itself, first after FENCED_CHECK_EVERY seconds, then twice as
  long each time up to FENCED_CHECK_MAX, and stays put when nobody
  answers.
"""

import concurrent.futures
import datetime
import http.client
import ipaddress
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

# The edge service's VRF: its name is fixed (services/edge).
VRF = "edge"
# A fenced border asks the provider first after this many seconds, then
# twice as long each time, up to FENCED_CHECK_MAX (two fenced candidates
# of a Robot account stay far below its 100 reads an hour).
FENCED_CHECK_EVERY = 60
FENCED_CHECK_MAX = 900
# The longest wait between two provider retries is the provider's
# timeout, and at least this (seconds).
MAX_BACKOFF = 30
# Seconds the provider keeps back from its timeout for its own exit.
DEADLINE_MARGIN = 3
# The extra read after acquiring and after a move comes this long after
# the provider's timeout (seconds).
RECHECK_MARGIN = 10
# A vote is written this often, and when it changes; it counts as long
# as this candidate saw it change so lately (seconds).
VOTE_EVERY = 10
VOTE_FRESH = 35
# How long a health address may take to answer (seconds).
HEALTH_TIMEOUT = 1
# The window of the provider's budget (seconds).
HOUR = 3600
# Neighbour states of a gateway that answers (or answered lately).
GATEWAY_GOOD = {"REACHABLE", "STALE", "DELAY", "PROBE", "PERMANENT", "NOARP"}
# `target_url` is asked this often at the start, each try at most
# TARGET_TIMEOUT seconds, TARGET_WAIT seconds apart.
TARGET_TRIES = 5
TARGET_TIMEOUT = 2
TARGET_WAIT = 2
# A provider's name for a server: an id, a name or an address.
TARGET_NAME = re.compile(r"[0-9A-Za-z._:-]{1,64}")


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


def own_target(cfg, wait=time.sleep):
    """The provider's name for this machine: `target` when it is set,
    else the answer of `target_url` (a server asks the provider's
    metadata service for its own id, so the id is in no config). Raises
    RuntimeError when nobody answers with a name."""
    if cfg["target"] is not None:
        return cfg["target"]
    url = cfg["target_url"]
    # never through a proxy: the answer depends on who asks
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    why = "not asked"
    for attempt in range(TARGET_TRIES):
        if attempt:
            wait(TARGET_WAIT)
        try:
            with opener.open(url, timeout=TARGET_TIMEOUT) as resp:
                answer = resp.read(256).decode(errors="replace").strip()
        except (OSError, ValueError, http.client.HTTPException) as error:
            why = str(error)
            continue
        if TARGET_NAME.fullmatch(answer):
            return answer
        why = f"bad answer {answer[:80]!r}"
    raise RuntimeError(f"cannot read this machine's name at the provider from {url} ({TARGET_TRIES} tries, the last: {why}): set 'target'")


def since(start, now):
    """Seconds from `start` to `now`; never (None) is infinitely long ago."""
    return float("inf") if start is None else now - start


class Budget:
    """An hourly budget of provider calls of one kind, over a sliding
    hour of this machine's monotonic clock."""

    def __init__(self, limit):
        self.limit = limit
        self.calls = []

    def take(self, now):
        self.calls = [when for when in self.calls if now - when < HOUR]
        if len(self.calls) >= self.limit:
            return False
        self.calls.append(now)
        return True


class System:
    """The decider's outside world: the clock, the cluster, FRR, the
    uplink, the provider and the anchor. The unit test replaces it."""

    def __init__(self, cfg):
        self.cfg = cfg
        self.prefixes = [ipaddress.ip_network(prefix, strict=False) for prefix in cfg["entry_prefixes"]]
        base = os.environ.get("CREDENTIALS_DIRECTORY", "")
        self.kube_flags = [f"--{flag}={os.path.join(base, name)}" for flag, name in sorted(cfg["kube_credentials"].items())]

    def clock(self):
        return time.monotonic()

    def log(self, msg):
        print(f"{self.cfg['node']} {msg}", flush=True)

    def kubectl(self, *args, stdin=None):
        return run(["kubectl", "--request-timeout=5s", *self.kube_flags, *args], stdin=stdin)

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

    def node_ready(self):
        code, out, _ = self.kubectl("get", "node", self.cfg["node"], "-o", "jsonpath={.status.conditions[?(@.type=='Ready')].status}")
        return code == 0 and out.strip() == "True", out.strip() or f"rc {code}"

    def drained(self):
        """The member is drained (`fabric-drain on`, `drained = true`, or
        the graceful shutdown of a stopping FRR): its BGP runs with
        `bgp graceful-shutdown`. Planned maintenance moves the address
        first."""
        code, out, _ = run(["vtysh", "-c", "show running-config"])
        return code == 0 and any(line.strip() == "bgp graceful-shutdown" for line in out.splitlines())

    def gateway_state(self, gateway):
        """The neighbour state of the provider's gateway on the uplink,
        after one probe: a border whose uplink or gateway is dead keeps
        its paths and its Ready node, and delivers no reply."""
        family = "-6" if ":" in gateway else "-4"
        run(["ping", family, "-c", "1", "-W", "1", "-I", self.cfg["uplink"], gateway], timeout=3)
        code, out, _ = run(["ip", "-j", family, "neigh", "show", "to", gateway, "dev", self.cfg["uplink"]])
        if code != 0:
            return []
        try:
            found = json.loads(out or "[]")
        except ValueError:
            return []
        return [state for entry in found if isinstance(entry, dict) for state in entry.get("state", [])]

    def healthy(self):
        ready, why = self.node_ready()
        if not ready:
            return False, f"node not Ready ({why})"
        # `local`: no FRR runs for the entry. `none`: the instance moves
        # no entry at all, only a site's gateway (specs/site.md §5).
        ecmp = self.cfg["entry_kind"] not in ("local", "none")
        if ecmp and self.drained():
            return False, "drained (bgp graceful-shutdown)"
        for gateway in self.cfg["gateways"]:
            states = self.gateway_state(gateway)
            if not GATEWAY_GOOD.intersection(states):
                return False, f"the gateway {gateway} on {self.cfg['uplink']} does not answer ({','.join(states) or 'no neighbour'})"
        if ecmp and self.entry_paths() == 0:
            return False, "no backend announces the entry to this border"
        return True, "ok"

    def leaving(self):
        """Whether this machine shuts down."""
        return os.path.exists(self.cfg["leaving"])

    def report(self, healthy, holding):
        """The state for the alert rules (monitoring's probe reads it)."""
        path, label = self.cfg["metrics"], f'{{floating_ip="{self.cfg["instance"]}"}}'
        try:
            with open(f"{path}.tmp", "w", encoding="utf-8") as handle:
                handle.write(f"clan_floating_ip_healthy{label} {int(healthy)}\nclan_floating_ip_holder{label} {int(holding)}\n")
            os.replace(f"{path}.tmp", path)
        except OSError as error:
            self.log(f"cannot write {path}: {error}")

    def answers(self, urls):
        """Whether one of the health addresses says 200."""
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        for url in urls:
            try:
                with opener.open(url, timeout=HEALTH_TIMEOUT) as resp:
                    if resp.status == 200:
                        return True
            except (OSError, ValueError, http.client.HTTPException):
                continue
        return False

    def read_votes(self):
        """Every candidate's vote: {node: (resource version, data)}."""
        votes = self.cfg["primary"]["votes"]
        code, out, err = self.kubectl("-n", self.cfg["lease"]["namespace"], "get", "configmap", *sorted(votes.values()), "-o", "json")
        if code != 0:
            raise RuntimeError(f"votes unreadable: {err.strip()[:120]}")
        obj = json.loads(out)
        found = {item["metadata"]["name"]: item for item in obj.get("items", [obj])}
        return {node: (found[name]["metadata"].get("resourceVersion"), found[name].get("data") or {}) for node, name in votes.items() if name in found}

    def write_vote(self, data):
        lease = self.cfg["lease"]
        name = self.cfg["primary"]["votes"][self.cfg["node"]]
        code, out, err = self.kubectl("-n", lease["namespace"], "get", "configmap", name, "-o", "json")
        if code != 0:
            return False, err.strip()[:160]
        # the object's labels are the cluster's: only `data` is ours
        obj = dict(json.loads(out), data=data)
        code, _, err = self.kubectl("replace", "-f", "-", stdin=json.dumps(obj))
        return code == 0, err.strip()[:160]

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

    def write_lease(self, obj, holder, placed=None, extra=None):
        # The written times are for people and for `kubectl get`: no
        # candidate compares them with its own clock.
        data = obj.get("data") or {}
        data.update(extra or {})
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
        timeout = self.cfg["provider"]["timeout"]
        env = dict(os.environ, FLOATING_IP_DEADLINE=str(max(1, timeout - DEADLINE_MARGIN)))
        code, out, err = run(self.cfg["provider"]["command"] + list(args), timeout=timeout, env=env)
        return code, out.strip(), err.strip()[:200]

    def anchor(self, action):
        """Run what the holder does for `action`: one command, or a list
        of commands (an edge entry and a site's gateway links move with
        one instance). The first that fails is the answer."""
        commands = self.cfg[action]
        if commands and isinstance(commands[0], str):
            commands = [commands]
        for command in commands:
            code, _, err = run(command)
            if code != 0:
                return code, err.strip()[:120]
        return 0, ""


class Anchor:
    """How this border announces the entry: `held` (plainly), `staged`
    (with a longer AS path, before the provider confirmed a move here),
    `yielding` (it gave up the lock: the next holder's `held` wins at
    once, D235), `released`, or None (not known yet). The state is put back every
    tick (something else may have changed it: a recreated link, a deploy
    that moved the anchor)."""

    def __init__(self, system):
        self.sys = system
        self.state = None
        self.done_this_tick = False

    def _apply(self, action, state, why):
        code, err = self.sys.anchor(action)
        self.done_this_tick = True
        if code == 0:
            if self.state != state:
                self.sys.log(f"{action} the entry ({why})")
            self.state = state
        else:
            self.sys.log(f"{action} the entry ({why}) failed: rc {code} {err}")

    def hold(self, why):
        self._apply("hold", "held", why)

    def stage(self, why):
        self._apply("stage", "staged", why)

    def release(self, why):
        if self.state != "released":
            code, err = self.sys.anchor("release")
            self.done_this_tick = True
            self.sys.log(f"release the entry ({why}): rc {code} {err}")
            if code == 0:
                self.state = "released"

    def give_way(self, why):
        """Held, and no longer the lock's holder. Without a command for
        it nothing changes: the anchor is released as before."""
        if self.state == "held" and self.sys.cfg["yield"]:
            self._apply("yield", "yielding", why)

    def reassert(self):
        if self.done_this_tick:
            return
        if self.state == "held":
            self.hold("re-assert")
        elif self.state == "staged":
            self.stage("re-assert")
        elif self.state == "yielding":
            self._apply("yield", "yielding", "re-assert")


class Primary:
    """What this candidate sees of the primary, what the others say, and
    who should have the address."""

    def __init__(self, cfg, system):
        self.cfg = cfg
        self.sys = system
        self.up = None
        self.since = None
        self.written = None
        self.written_at = None
        # the last refusal that was logged
        self.refused = None
        # node -> (resource version, when we saw it change)
        self.seen = {}
        self.votes = {}

    def observe(self):
        now = self.sys.clock()
        up = all(self.sys.answers(urls) for urls in self.cfg["health"])
        if up != self.up:
            self.sys.log(f"the primary {self.cfg['name']} {'answers' if up else 'does not answer'}")
            self.up, self.since = up, now
        seconds = int(now - self.since)
        vote = (up, seconds >= self.cfg["down_after"])
        if vote != self.written or since(self.written_at, now) >= VOTE_EVERY:
            good, err = self.sys.write_vote({"primary": "up" if up else "down", "seconds": str(seconds)})
            if good:
                self.written, self.written_at, self.refused = vote, now, None
            elif err != self.refused:
                self.refused = err
                self.sys.log(f"vote not written: {err}")

    def count(self):
        now = self.sys.clock()
        self.votes = {}
        for node, (version, data) in self.sys.read_votes().items():
            if node not in self.seen:
                # an old vote says nothing until it changes
                self.seen[node] = (version, None)
            elif self.seen[node][0] != version:
                self.seen[node] = (version, now)
            if since(self.seen[node][1], now) <= VOTE_FRESH:
                try:
                    self.votes[node] = (data.get("primary"), int(data.get("seconds") or 0))
                except ValueError:
                    continue

    def agreed(self, state, seconds):
        return sum(1 for vote, held in self.votes.values() if vote == state and held >= seconds) >= self.cfg["quorum"]

    def decide(self, serving, request):
        """(who should serve, why), or None: as it is."""
        if serving == "primary":
            if request == "standby":
                return "standby", "requested"
            if self.agreed("down", self.cfg["down_after"]):
                return "standby", f"the primary is down: {self.votes}"
            return None
        if request == "standby":
            return None
        if request == "primary":
            return ("primary", "requested") if self.agreed("up", 0) else None
        if self.cfg["return_auto"] and self.agreed("up", self.cfg["return_after"]):
            return "primary", f"the primary is well for {self.cfg['return_after']} s"
        return None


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
        provider = cfg["provider"]
        self.provider_timeout = provider["timeout"]
        self.max_backoff = max(MAX_BACKOFF, self.provider_timeout)
        self.reads = Budget(provider["reads_per_hour"])
        self.moves = Budget(provider["moves_per_hour"])
        self.me = cfg["node"]
        self.target = cfg["target"]
        self.anchor = Anchor(system)
        self.primary = Primary(cfg["primary"], system) if cfg["primary"] else None
        # who should have the address: this holder, or the primary
        self.to_primary = False
        # when this machine began to serve
        self.serving_since = None
        self.last_read_fail = None
        self.last_fenced_check = None
        self.fenced_every = FENCED_CHECK_EVERY
        self.holding = False
        self.last_renew = None
        self.verified = {}
        self.backoff = 0
        self.next_try = None
        self.recheck_at = None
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
        self.backoff = min(self.max_backoff, max(2, self.backoff * 2))
        self.next_try = self.sys.clock() + self.backoff
        self.log(f"{msg} (retry in {self.backoff} s; the address stays)")

    def provider(self, *args):
        """One provider call within its budget: (rc, out, err); over the
        budget the call is not made (rc None)."""
        budget = self.moves if args[0] == "move" else self.reads
        if not budget.take(self.sys.clock()):
            return None, "", f"over this candidate's budget of {budget.limit} {args[0]} calls an hour"
        return self.sys.provider(*args)

    def each(self, action, addresses, *args):
        """The same call for every address at once, each answer as it
        comes: a move takes a provider seconds, and one after another they
        would add up (D238). The budget is taken here, in one thread."""
        budget = self.moves if action == "move" else self.reads
        allowed = []
        for addr in addresses:
            if budget.take(self.sys.clock()):
                allowed.append(addr)
            else:
                yield addr, (None, "", f"over this candidate's budget of {budget.limit} {action} calls an hour")
        if not allowed:
            return
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(allowed)) as pool:
            calls = {pool.submit(self.sys.provider, action, addr, *args): addr for addr in allowed}
            for call in concurrent.futures.as_completed(calls):
                yield calls[call], call.result()

    def recheck_later(self):
        """One more read of the provider after its timeout: a move that
        was still running (an older holder's, or our own that timed out)
        may land after this one."""
        self.recheck_at = self.sys.clock() + self.provider_timeout + RECHECK_MARGIN

    def serves_badly(self, now):
        """This machine should serve and its own front does not answer."""
        if self.anchor.state not in ("held", "staged"):
            self.serving_since = None
            return False
        if self.serving_since is None:
            self.serving_since = now
        if not self.cfg["local_health"] or now - self.serving_since < self.cfg["serve_grace"]:
            return False
        return not all(self.sys.answers(urls) for urls in self.cfg["local_health"])

    def choose(self, lease):
        """The holder, right after it renewed: who should have the
        address. The answer is in the lock before anything moves."""
        spec = lease.get("data") or {}
        serving = spec.get("serving") or "primary"
        request = spec.get("request") or ""
        try:
            self.primary.count()
            wanted = self.primary.decide(serving, request)
        except (RuntimeError, ValueError) as error:
            self.log(f"{error}: the address stays")
            wanted = None
        if wanted:
            extra = {"serving": wanted[0]}
            if wanted[0] == "primary":
                extra["request"] = ""
            current = self.sys.read_lease()
            if ((current.get("data") or {}).get("holderIdentity")) != self.me:
                return False
            good, err = self.sys.write_lease(current, self.me, None, extra)
            if not good:
                self.log(f"cannot record {wanted[0]}: {err}")
                return False
            self.log(f"the {wanted[0]} should have the address ({wanted[1]})")
            serving = wanted[0]
            self.verified = {}
            self.backoff, self.next_try = 0, None
        elif request == "primary" and serving == "primary":
            self.sys.write_lease(self.sys.read_lease(), self.me, None, {"request": ""})
        self.to_primary = serving == "primary"
        return True

    def placed(self):
        """What the holder writes about where the provider points."""
        if self.here:
            return self.me
        if self.primary and self.to_primary and all(addr in self.verified for addr in self.cfg["addresses"]):
            return self.primary.cfg["name"]
        return None

    def tick(self):
        self.anchor.done_this_tick = False
        try:
            self.decide()
        finally:
            self.anchor.reassert()
            self.sys.report(self.good_since is not None, self.holding)

    def fenced(self, t, error):
        """The lock cannot be read: self-fence, and ask the provider
        whether the address is still ours. Nobody answers: stay put."""
        self.last_read_fail = t
        if self.holding and since(self.last_renew, t) > self.renew_deadline:
            self.holding = False
            self.log(f"self-fence: cannot renew for {self.renew_deadline} s ({error})")
            self.anchor.give_way("another one may take over")
        if self.holding or self.anchor.state == "released" or since(self.last_fenced_check, t) < self.fenced_every:
            return
        if self.last_fenced_check is not None:
            self.fenced_every = min(FENCED_CHECK_MAX, self.fenced_every * 2)
        self.last_fenced_check = t
        for addr in self.cfg["addresses"]:
            code, out, err = self.provider("holder", addr)
            good, current = parse_target(out) if code == 0 else (False, f"rc {code} {err}")
            if not good:
                self.log(f"fenced: provider holder {addr}: {current}; the entry stays")
                return
            if current == self.target:
                if self.anchor.state not in ("held", "yielding"):
                    self.anchor.hold("fenced: the provider points here")
                return
        self.anchor.release("the provider points elsewhere")

    def decide(self):
        t = self.sys.clock()
        try:
            ok, why = self.sys.healthy()
        except (OSError, ValueError) as error:
            ok, why = False, f"health check failed: {error}"
        leaving = self.sys.leaving()
        if leaving:
            ok, why = False, "this machine shuts down"
        if ok and self.serves_badly(t):
            ok, why = False, "this machine serves and its own health address does not answer"
        if self.primary:
            self.primary.observe()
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
        # The Lease's age is judged at the read, not at the tick's start:
        # a slow health check must not age it (DP-K22, the takeover margin)
        read_at = self.sys.clock()
        self.last_fenced_check = None
        self.fenced_every = FENCED_CHECK_EVERY
        spec = lease.get("data") or {}
        meta = lease.get("metadata") or {}
        holder = spec.get("holderIdentity") or None
        renew = spec.get("renewTime")
        # expiry on local observation: when did WE last see it change
        mark = (meta.get("resourceVersion"), holder, renew)
        if mark != self.seen:
            self.seen = mark
            self.observed_at = read_at
        age = read_at - self.observed_at
        expired = renew is None or age > self.duration
        placed = spec.get("placedOn")
        if holder == self.me:
            if not ok and (leaving or t - self.bad_since >= self.release_after):
                good, err = self.sys.write_lease(lease, "")
                self.holding = False
                self.here = set()
                self.log(f"release the lease: {why} for {round(t - self.bad_since)} s (written: {good} {err})")
                if good:
                    self.anchor.give_way("the lock is free")
                return
            if not ok:
                self.log(f"unhealthy ({why}) for {round(t - self.bad_since)} s: holding on")
            good, err = self.sys.write_lease(lease, self.me, self.placed())
            if good and self.primary and not self.choose(lease):
                return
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
                    self.anchor.give_way("another one may take over")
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
                # the old holder's move may still be running
                self.recheck_later()
                self.log(f"acquired lease (previous holder {prev}, expired {expired}, placed on {placed or '-'})")
            else:
                self.log(f"acquire lost the race: {err}")
            return
        else:
            if self.holding:
                self.log(f"not the holder any more (holder {holder})")
            self.holding = False
            self.here = set()
            self.recheck_at = None
            if placed and placed != self.me:
                self.anchor.release(f"the provider points at {placed}")
            else:
                self.anchor.give_way("not the holder")
            return
        self.place()

    def place(self):
        """The holder: make the provider point at us."""
        now = self.sys.clock()
        if not self.holding or since(self.last_renew, now) > self.renew_deadline or (self.next_try is not None and now < self.next_try):
            return
        if self.recheck_at is not None and now >= self.recheck_at:
            self.recheck_at = None
            self.verified = {}
            self.log("read the provider once more: a move that was still running may have landed")
        if self.primary and self.to_primary:
            self.place_primary()
            return
        if self.here and self.anchor.state == "yielding":
            self.anchor.hold("the holder again")
        points, problem = self.pointing()
        moving = []
        for addr, current in points.items():
            if current == self.target:
                self.verified[addr] = self.sys.clock()
                self.here.add(addr)
                self.anchor.hold("the provider points here")
            else:
                self.here.discard(addr)
                moving.append(addr)
        if moving:
            if since(self.last_renew, self.sys.clock()) > self.renew_deadline:
                return
            if not self.here:
                # ready before the first packet arrives, without drawing
                # replies away from the old holder (DP-F24)
                self.anchor.stage("about to move the address here")
            for addr, (code, _, err) in self.each("move", moving, self.target):
                if code != 0:
                    problem = f"provider move {addr}: rc {code} {err}"
                    continue
                self.verified[addr] = self.sys.clock()
                self.here.add(addr)
                self.anchor.hold("the provider confirmed the move")
                self.log(f"moved {addr}: {points[addr]} -> {self.target}")
            self.recheck_later()
            # another address of the instance still points here: its
            # replies need the anchor
            if not self.here:
                self.anchor.release("the move failed and no address of the instance points here")
        self.settle(problem)

    def pointing(self):
        """Where the provider points each address that is due for a look:
        ({address: target}, the last problem or None)."""
        due = [addr for addr in self.cfg["addresses"] if since(self.verified.get(addr), self.sys.clock()) >= self.verify_every]
        points, problem = {}, None
        for addr, (code, out, err) in self.each("holder", due):
            good, current = parse_target(out) if code == 0 else (False, f"rc {code} {err}")
            if good:
                points[addr] = current
            else:
                problem = f"provider holder {addr}: {current}"
        return {addr: points[addr] for addr in due if addr in points}, problem

    def settle(self, problem):
        if problem:
            self.fail(problem)
        else:
            self.backoff = 0

    def place_primary(self):
        """The holder: make the provider point at the primary, then rest."""
        target = self.primary.cfg["target"]
        points, problem = self.pointing()
        for addr, current in points.items():
            self.verified.pop(addr, None)
            if current == self.target:
                self.here.add(addr)
        moving = [addr for addr, current in points.items() if current != target]
        if moving and since(self.last_renew, self.sys.clock()) > self.renew_deadline:
            return
        for addr, (code, _, err) in self.each("move", moving, target):
            if code != 0:
                problem = f"provider move {addr}: rc {code} {err}"
                continue
            self.log(f"moved {addr}: {points[addr]} -> {target} (the primary)")
            points[addr] = target
        if moving:
            self.recheck_later()
        for addr, current in points.items():
            if current == target:
                self.verified[addr] = self.sys.clock()
                self.here.discard(addr)
        self.settle(problem)
        if not problem:
            self.anchor.release(f"the provider points at the primary {self.primary.cfg['name']}")


def main():
    with open(sys.argv[1], encoding="utf-8") as handle:
        cfg = json.load(handle)
    system = System(cfg)
    try:
        cfg["target"] = own_target(cfg)
    except RuntimeError as error:
        system.log(f"{error}; nothing moves")
        sys.exit(1)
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
