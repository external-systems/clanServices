"""The decider's rules without a cluster (specs/floating-ip.md section 4).

    decider_test.py <dir of decider.py>

Drives `Decider.tick()` against a fake world (clock, lock, provider,
anchor). Prints one RESULT line per case; exits 1 when a case fails.
"""

import http.server
import json
import sys
import threading

sys.path.insert(0, sys.argv[1])
import decider  # noqa: E402

FAILED = []

CFG = {
    "instance": "web", "node": "me", "target": "102", "target_url": None,
    "addresses": ["203.0.113.10", "2001:db8:f00::1"],
    "entry": "web", "entry_kind": "ecmp", "entry_prefixes": ["203.0.113.10/32"], "anchors": [],
    "uplink": "up0", "gateways": ["203.0.113.1"],
    "provider": {"command": ["fake"], "timeout": 30, "reads_per_hour": 100000, "moves_per_hour": 100000},
    "hold": ["hold"], "stage": ["stage"], "release": ["release"], "yield": [["yield"]],
    "lease": {"namespace": "kube-system", "name": "floating-ip-web", "duration": 15, "renew_deadline": 10, "tick": 2},
    "verify_every": 300, "kube_credentials": {},
    "release_after": 10, "healthy_for": 4, "takeover_grace": 60,
    "local_health": [], "serve_grace": 60, "primary": None,
    "leaving": "/nonexistent", "metrics": "/nonexistent",
}
PRIMARY = {
    "name": "gate", "target": "101", "health": [["primary"]],
    "votes": {"me": "vote-me", "b": "vote-b", "c": "vote-c"}, "quorum": 2,
    "down_after": 6, "return_auto": True, "return_after": 600,
}
STATES = {"hold": "held", "stage": "staged", "release": "released", "yield": "yielding"}


def result(name, ok, detail=""):
    print(f"RESULT {'PASS' if ok else 'FAIL'} {name} {detail}".rstrip())
    if not ok:
        FAILED.append(name)


class World:
    """The fake outside world. `wall` is the holder's clock as written
    into the lock; `now` is this candidate's monotonic clock."""

    def __init__(self, cfg=None):
        self.cfg = dict(CFG, **(cfg or {}))
        self.now = 1000.0
        self.ok = True
        self.lock = {"metadata": {"resourceVersion": "1"}, "data": {}}
        self.rv = 1
        self.lock_up = True
        # address -> what `holder` prints (a JSON text), or an rc
        self.points = {addr: json.dumps({"target": "101"}) for addr in self.cfg["addresses"]}
        self.move_rc = {}
        self.provider_up = True
        self.calls = []
        self.timed = []
        self.anchor_up = True
        self.anchor_state = None
        # the anchor's state each time `move` was called
        self.anchor_at_move = []
        self.lines = []
        # a health check that takes this long, and what happens meanwhile
        self.health_takes = 0
        self.during_health = None
        self.primary_up = True
        self.front_up = True
        self.votes = {}
        self.shuts_down = False
        self.reported = None
        # when this candidate first wrote itself as the holder
        self.taken_at = None

    # --- the System interface ---
    def clock(self):
        return self.now

    def log(self, msg):
        self.lines.append(msg)

    def healthy(self):
        self.now += self.health_takes
        if self.during_health:
            self.during_health()
        return (True, "ok") if self.ok else (False, "no path")

    def leaving(self):
        return self.shuts_down

    def report(self, healthy, holding):
        self.reported = (healthy, holding)

    def read_lease(self):
        if not self.lock_up:
            raise RuntimeError("lock unreadable")
        return json.loads(json.dumps(self.lock))

    def answers(self, urls):
        return self.primary_up if urls == ["primary"] else self.front_up

    def read_votes(self):
        return json.loads(json.dumps(self.votes))

    def write_vote(self, data):
        self.vote("me", data)
        return True, ""

    def vote(self, node, data):
        self.rv += 1
        self.votes[node] = (str(self.rv), data)

    def others_vote(self, up, seconds=1000, nodes=("b", "c")):
        for node in nodes:
            self.vote(node, {"primary": "up" if up else "down", "seconds": str(seconds)})

    def write_lease(self, obj, holder, placed=None, extra=None):
        if obj["metadata"]["resourceVersion"] != self.lock["metadata"]["resourceVersion"]:
            return False, "conflict"
        data = dict(obj.get("data") or {}, **(extra or {}))
        if placed is not None:
            data["placedOn"] = placed
        data["holderIdentity"] = holder
        data["renewTime"] = "1970-01-01T00:00:00.000000Z"
        if holder == "me" and self.taken_at is None:
            self.taken_at = self.now
        self.bump(data)
        return True, ""

    def provider(self, *args):
        self.calls.append(args)
        self.timed.append((self.now, args))
        if not self.provider_up:
            return 75, "", "down"
        if args[0] == "holder":
            answer = self.points[args[1]]
            if isinstance(answer, int):
                return answer, "", "error"
            return 0, answer, ""
        if args[0] == "move":
            self.anchor_at_move.append(self.anchor_state)
            rc = self.move_rc.get(args[1], 0)
            if rc == 0:
                self.points[args[1]] = json.dumps({"target": args[2]})
            return rc, "", "" if rc == 0 else "refused"
        return 2, "", "usage"

    def anchor(self, action):
        self.calls.append(("anchor", action))
        if not self.anchor_up:
            return 1, "no link"
        self.anchor_state = STATES[action]
        return 0, ""

    # --- helpers ---
    def bump(self, data):
        self.rv += 1
        self.lock = {"metadata": {"resourceVersion": str(self.rv)}, "data": data}

    def other_renews(self, holder="other", placed="other", wall="1970-01-01T00:00:00.000000Z"):
        """Another holder renews: a new resource version, its own clock."""
        self.bump({"holderIdentity": holder, "renewTime": wall, "placedOn": placed})

    def run(self, decide, ticks, every=2.0, between=None):
        for _ in range(ticks):
            self.now += every
            if between:
                between()
            decide.tick()

    def count(self, *call):
        return sum(1 for c in self.calls if c[: len(call)] == call)

    def reads_between(self, start, end):
        return sum(1 for when, call in self.timed if call[0] == "holder" and start <= when < end)


def make(cfg=None):
    world = World(cfg)
    return world, decider.Decider(world.cfg, world)


def case_parse():
    good = [
        ('{"target": "102"}', (True, "102")),
        ('{"target": 102}', (True, "102")),
        ('{"target": null}', (True, None)),
    ]
    bad = ["null", "", "garbage", "[]", '{"x": 1}', '{"target": true}', '{"target": {"a": 1}}']
    ok = all(decider.parse_target(text) == want for text, want in good) and all(not decider.parse_target(text)[0] for text in bad)
    result("parse-target", ok)


def case_take_and_move():
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    ok = world.lock["data"]["holderIdentity"] == "me" and json.loads(world.points["203.0.113.10"])["target"] == "102" and d.anchor.state == "held"
    result("take-and-move", ok, f"holder {world.lock['data'].get('holderIdentity')} points {world.points}")


def case_moves_together():
    """D238: the moves of one instance run at the same time: each waits
    here until the other has begun."""
    world, d = make()
    both = threading.Barrier(2, timeout=5)
    real, met = world.provider, []

    def provider(*args):
        if args[0] == "move":
            try:
                both.wait()
                met.append(args[1])
            except threading.BrokenBarrierError:
                pass
        return real(*args)

    world.provider = provider
    world.run(d, 6)
    result("addresses-move-at-the-same-time", len(met) == 2 and d.anchor.state == "held", f"{met}, state {d.anchor.state}")


def case_leaving():
    """D247: a machine that shuts down gives the lock up at its next tick
    and takes nothing; an unhealthy one waits `release_after`."""
    got = {}
    for name in ("shuts_down", "ok"):
        world, d = make()
        world.run(d, 6)
        setattr(world, name, name == "shuts_down")
        world.run(d, 1)
        got[name] = (world.lock["data"]["holderIdentity"], d.anchor.state)
        if name == "shuts_down":
            world.run(d, 20)
            again = world.lock["data"]["holderIdentity"]
    result("a-shutdown-releases-at-once", got["shuts_down"] == ("", "yielding") and again == "", f"{got['shuts_down']}, 40 s later {again!r}")
    result("control-an-unhealthy-holder-waits", got["ok"] == ("me", "held"), f"{got['ok']}")


def case_all_bad():
    """D247: when no candidate is healthy the address stays, and the
    metrics say that nobody holds the lock."""
    world, d = make()
    world.run(d, 6)
    well, moves = world.reported, world.count("move")
    world.ok = False
    world.run(d, 60)
    stays = world.count("move") == moves and d.anchor.state == "yielding" and all(json.loads(p)["target"] == "102" for p in world.points.values())
    result("all-bad-stays-and-is-reported", stays and well == (True, True) and world.reported == (False, False), f"moves {moves}, anchor {d.anchor.state}, reported {well} then {world.reported}")
    world.ok = True
    world.run(d, 6)
    result("control-well-again-takes-the-lock", world.reported == (True, True) and world.count("move") == moves, f"reported {world.reported}")


def case_reassert():
    """A held anchor is put back every tick, not only after a verify."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    before = world.count("anchor", "hold")
    world.run(d, 10)
    after = world.count("anchor", "hold")
    result("anchor-reasserted-every-tick", after - before == 10, f"{after - before} holds in 10 ticks")


def case_reassert_control():
    """Control: a border that never held runs no hold."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.other_renews()
    world.run(d, 5, between=world.other_renews)
    result("control-no-hold-without-holding", world.count("anchor", "hold") == 0, f"{world.count('anchor', 'hold')} holds")


def case_partial_move():
    """One address placed here, the other's move fails: the entry stays held."""
    world, d = make()
    world.move_rc["2001:db8:f00::1"] = 1
    world.run(d, 20)
    released = world.count("anchor", "release")
    ok = released == 0 and d.anchor.state == "held" and json.loads(world.points["203.0.113.10"])["target"] == "102"
    result("failed-move-keeps-entry-while-another-points-here", ok, f"releases {released} state {d.anchor.state}")


def case_partial_move_control():
    """Control: when no address points here, a failed move releases."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.move_rc["203.0.113.10"] = 1
    world.run(d, 6)
    result("control-failed-move-releases-when-nothing-points-here", world.count("anchor", "release") >= 1, f"releases {world.count('anchor', 'release')}")


def case_bad_output():
    """Non-JSON or null provider output is a provider error: no crash, no move."""
    for text in ("null", "garbage", '{"x": 1}'):
        world, d = make({"addresses": ["203.0.113.10"]})
        world.points["203.0.113.10"] = text
        try:
            world.run(d, 10)
            crashed = False
        except Exception as error:  # noqa: BLE001
            crashed = repr(error)
        moves = world.count("move")
        result(f"bad-output-{text[:8]}", not crashed and moves == 0 and d.backoff > 0, f"crashed {crashed} moves {moves} backoff {d.backoff}")


def case_fenced_bad_output():
    """A fenced border that reads garbage from the provider keeps the entry."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    world.lock_up = False
    world.points["203.0.113.10"] = "null"
    try:
        world.run(d, 40)
        crashed = False
    except Exception as error:  # noqa: BLE001
        crashed = repr(error)
    result("fenced-bad-output-keeps-entry", not crashed and world.count("anchor", "release") == 0, f"crashed {crashed}")


def case_skew():
    """A live holder whose clock is far behind ours (its renewTime is old)
    keeps the Lease: expiry is judged on our own observation."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.other_renews()
    world.run(d, 30, between=world.other_renews)
    result("skewed-live-holder-keeps-lease", world.lock["data"]["holderIdentity"] == "other" and world.count("move") == 0, f"holder {world.lock['data']['holderIdentity']}")


def case_skew_control():
    """Control: a holder that stops renewing loses the Lease after `duration`
    of our own clock, not before."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.other_renews(wall="2999-01-01T00:00:00.000000Z")
    world.run(d, 7)  # 14 s: below duration
    early = world.lock["data"]["holderIdentity"]
    world.run(d, 3)  # 20 s
    late = world.lock["data"]["holderIdentity"]
    result("control-dead-holder-expires-on-our-clock", early == "other" and late == "me", f"at 14 s {early}, at 20 s {late}")


def case_unhealthy_holder():
    """DP-K22: an unhealthy holder never moves the address to itself."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    world.ok = False
    world.points["203.0.113.10"] = json.dumps({"target": "999"})
    d.verified = {}
    world.run(d, 3)  # 6 s: below release_after
    result("unhealthy-holder-does-not-move", world.count("move") == 1 and world.lock["data"]["holderIdentity"] == "me", f"moves {world.count('move')}")


def case_unhealthy_holder_control():
    """Control: the same holder, healthy, moves the address back."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    world.points["203.0.113.10"] = json.dumps({"target": "999"})
    d.verified = {}
    world.run(d, 3)
    result("control-healthy-holder-moves", world.count("move") == 2, f"moves {world.count('move')}")


def case_deadline():
    """The provider is told its deadline below the decider's timeout."""
    command = [sys.executable, "-c", "import os; print(os.environ['FLOATING_IP_DEADLINE'])"]
    system = decider.System(dict(CFG, provider=dict(CFG["provider"], command=command)))
    code, out, _ = system.provider()
    result("provider-deadline-below-timeout", code == 0 and out == str(CFG["provider"]["timeout"] - decider.DEADLINE_MARGIN), f"rc {code} out {out!r}")


def case_staged_move():
    """R15a, DP-F24: the anchor is staged (a longer AS path) while the
    move runs and held plainly once the provider confirmed it."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    ok = world.anchor_at_move == ["staged"] and world.anchor_state == "held" and world.count("move") == 1
    result("anchor-staged-during-move-held-after", ok, f"at the move {world.anchor_at_move}, now {world.anchor_state}")


def case_staged_move_control():
    """Control: the probe sees a plain anchor where one is due: an address
    that already points here keeps the anchor held through the other's move."""
    world, d = make()
    world.points["203.0.113.10"] = json.dumps({"target": "102"})
    world.run(d, 6)
    result("control-held-anchor-stays-held-for-another-address", world.anchor_at_move == ["held"], f"at the move {world.anchor_at_move}")


def case_staged_failed_move():
    """A failed move takes the staged anchor away again."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.move_rc["203.0.113.10"] = 1
    world.run(d, 6)
    result("failed-move-releases-staged-anchor", world.anchor_at_move[:1] == ["staged"] and world.anchor_state == "released", f"at the move {world.anchor_at_move}, now {world.anchor_state}")


def give_way(world_cfg=None):
    """A holder that turns unhealthy: the anchor's state after it gave up
    the lock, and after another one has the address."""
    world, d = make({"addresses": ["203.0.113.10"], **(world_cfg or {})})
    world.run(d, 6)
    before = world.anchor_state
    world.ok = False
    world.run(d, 8)
    given_up = (world.lock["data"]["holderIdentity"], world.anchor_state)
    world.bump(dict(world.lock["data"], holderIdentity="other", placedOn="other"))
    world.run(d, 1)
    return before, given_up, world.anchor_state


def case_give_way():
    """D235: it keeps the replies until the next holder has the address,
    and cannot keep them after that: no wait for its next tick."""
    got = give_way()
    result("old-holder-yields-with-the-lock", got == ("held", ("", "yielding"), "released"), f"{got}")


def case_give_way_control():
    """Control: without the command the anchor stays plain, as before."""
    got = give_way({"yield": []})
    result("control-without-yield-it-stays-held", got == ("held", ("", "held"), "released"), f"{got}")


def case_give_way_back():
    """It is well again and takes the lock back: a plain anchor."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    world.ok = False
    world.run(d, 8)
    yielded = world.anchor_state
    world.ok = True
    world.run(d, 8)
    result("holder-again-holds-plainly", yielded == "yielding" and world.anchor_state == "held", f"{yielded}, then {world.anchor_state}")


def slow_health_takeover(health_takes):
    """A holder that renews last during this candidate's slow health check,
    then dies; the candidate's next checks are fast. Returns (seconds
    from the last renewal to the takeover, the duration)."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.other_renews()
    last = {"at": world.now}

    def renew():
        world.other_renews()
        last["at"] = world.now

    world.health_takes = health_takes
    world.during_health = renew
    world.run(d, 5)
    world.health_takes = 0
    world.during_health = None
    world.run(d, 20)
    took = None if world.taken_at is None else world.taken_at - last["at"]
    return took, CFG["lease"]["duration"]


def case_slow_health():
    """R15b, DP-K22: the Lease's age is taken at the read. A health check
    of 6 s during which the holder renewed must not shorten the takeover
    margin: no takeover before `duration` after the last renewal."""
    took, duration = slow_health_takeover(6)
    result("slow-health-keeps-takeover-margin", took is not None and took > duration, f"takeover {took} s after the last renewal (duration {duration})")


def case_slow_health_control():
    """Control: the dead holder is still taken over, soon after `duration`."""
    took, duration = slow_health_takeover(6)
    result("control-dead-holder-taken-after-slow-health", took is not None and took <= duration + 6, f"takeover {took} s after the last renewal")


def late_move(lands_after):
    """This candidate takes a free Lease and moves the address; an older
    move lands `lands_after` seconds after the acquire. Returns (where the
    address points 100 s after the acquire, the moves)."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    acquired = world.now
    landed = {"done": False}

    def land():
        if not landed["done"] and world.now - acquired >= lands_after:
            landed["done"] = True
            world.points["203.0.113.10"] = json.dumps({"target": "101"})

    world.run(d, 50, between=land)
    return json.loads(world.points["203.0.113.10"])["target"], world.count("move")


def case_recheck():
    """R15c: an older holder's move that lands after ours is seen one
    provider timeout (plus a margin) after our move, not after verifyEvery."""
    where, moves = late_move(20)
    result("late-move-seen-at-the-recheck", where == "102" and moves == 2, f"points at {where}; moves {moves}")


def case_recheck_control():
    """Control: a move that lands after the one recheck is not seen
    within 100 s: the recheck is what found the first one, once."""
    where, moves = late_move(70)
    result("control-move-after-the-recheck-waits-for-verify", where == "101" and moves == 1, f"points at {where}; moves {moves}")


class Probes(decider.System):
    """The real health judgement over fake probes."""

    def __init__(self, drained=False, gateway=("REACHABLE",), paths=2, kind="ecmp"):
        super().__init__(dict(CFG, entry_kind=kind))
        self.fake = {"drained": drained, "gateway": list(gateway), "paths": paths}

    def node_ready(self):
        return True, "True"

    def drained(self):
        return self.fake["drained"]

    def gateway_state(self, gateway):
        return self.fake["gateway"]

    def entry_paths(self):
        return self.fake["paths"]


def case_health():
    """R15d, DP-K22: a drained member and a dead uplink gateway are unhealthy."""
    drained = Probes(drained=True).healthy()
    failed = Probes(gateway=["FAILED"]).healthy()
    absent = Probes(gateway=[]).healthy()
    incomplete = Probes(gateway=["INCOMPLETE"]).healthy()
    ok = not drained[0] and not failed[0] and not absent[0] and not incomplete[0]
    result("drained-or-dead-gateway-is-unhealthy", ok, f"drained {drained}; failed {failed}; absent {absent}; incomplete {incomplete}")


def case_health_control():
    """Control: the same border, undrained, with an answering gateway, is
    healthy (also with a stale neighbour entry); without a path it is not."""
    good = Probes().healthy()
    stale = Probes(gateway=["STALE"]).healthy()
    nopath = Probes(paths=0).healthy()
    result("control-serving-border-is-healthy", good[0] and stale[0] and not nopath[0], f"{good}; stale {stale}; no path {nopath}")


def case_health_local():
    """D172: with the entry kind `local` no FRR runs for the entry. The
    holder is healthy without a path and whatever FRR's drain says; a
    dead gateway still makes it unhealthy (the control)."""
    nopath = Probes(paths=0, drained=True, kind="local").healthy()
    failed = Probes(gateway=["FAILED"], kind="local").healthy()
    result("local-entry-asks-no-frr", nopath[0] and not failed[0], f"no path, drained {nopath}; dead gateway {failed}")


def case_health_gateway_only():
    """specs/site.md §5: an instance that moves only a site's gateway has
    no entry (`entry_kind` "none"): no FRR is asked, a Ready node is
    healthy. The control: the same probes with an entry are unhealthy."""
    none = Probes(paths=0, drained=True, kind="none").healthy()
    ecmp = Probes(paths=0, drained=True, kind="ecmp").healthy()
    result("gateway-only-instance-asks-no-frr", none[0] and not ecmp[0], f"none {none}; ecmp {ecmp}")


def case_action_lists():
    """An action is one command or a list of commands (the entry's anchor
    and a site's links): each runs in order, and the first failure is
    the answer. The control: one command, as before."""
    system = decider.System(dict(CFG, hold=[["true"], ["true"]], stage=[["true"], ["false"], ["true"]], release=["true"]))
    both = system.anchor("hold")
    failed = system.anchor("stage")
    single = system.anchor("release")
    empty = decider.System(dict(CFG, hold=[])).anchor("hold")
    ok = both[0] == 0 and failed[0] != 0 and single[0] == 0 and empty[0] == 0
    result("actions-run-every-command-and-stop-at-a-failure", ok, f"both {both}; one fails {failed}; single {single}; none {empty}")


def fenced_reads(hours):
    """A holder that loses the cluster: its provider reads per hour."""
    world, d = make({"addresses": ["203.0.113.10"]})
    world.run(d, 6)
    world.lock_up = False
    start = world.now
    world.run(d, int(hours * 3600 / 2))
    return [world.reads_between(start + hour * 3600, start + (hour + 1) * 3600) for hour in range(hours)], world.count("anchor", "release")


def case_fenced_backoff():
    """R17: a fenced holder backs off: from the second hour at most four
    reads an hour per address (two candidates stay far under Robot's 100)."""
    per_hour, released = fenced_reads(3)
    result("fenced-holder-backs-off", per_hour[1] <= 4 and per_hour[2] <= 4 and released == 0, f"reads per hour {per_hour}; releases {released}")


def case_fenced_backoff_control():
    """Control: it still asks: several reads in its first hour."""
    per_hour, _ = fenced_reads(1)
    result("control-fenced-holder-still-asks", per_hour[0] >= 4, f"reads in the first hour {per_hour}")


def budget_reads(reads_per_hour):
    world, d = make({"addresses": ["203.0.113.10"], "verify_every": 30,
                     "provider": dict(CFG["provider"], reads_per_hour=reads_per_hour)})
    world.run(d, 6)
    start = world.now
    world.run(d, 1800)
    return world.reads_between(start, start + 3600)


def case_budget():
    """R17: the decider's own rate limit: a holder that verifies every
    30 s makes at most its budget of reads in an hour."""
    reads = budget_reads(10)
    result("reads-stay-within-the-budget", reads <= 10, f"{reads} reads in an hour, budget 10")


def case_budget_control():
    """Control: with a large budget the same holder reads far more."""
    reads = budget_reads(100000)
    result("control-large-budget-reads-more", reads >= 100, f"{reads} reads in an hour")


def failing_moves(timeout):
    world, d = make({"addresses": ["203.0.113.10"], "provider": dict(CFG["provider"], timeout=timeout)})
    world.move_rc["203.0.113.10"] = 75
    world.run(d, 1800)
    return world.count("move")


def case_backoff_cap():
    """R17: a failing move retries no sooner than the provider's timeout
    (Robot: a POST may block for the whole switch)."""
    moves = failing_moves(150)
    result("failing-moves-back-off-to-the-timeout", moves <= 3600 // 150 + 8, f"{moves} moves in an hour (the back-off ramps up first)")


def case_backoff_cap_control():
    """Control: with a 30 s timeout the same failure retries more often."""
    moves = failing_moves(30)
    result("control-short-timeout-retries-more", moves >= 3600 // 30 - 10, f"{moves} moves in an hour")


class Metadata:
    """A metadata service on the loopback: it answers each request with
    the next of `answers` (a status and a text), the last one for ever."""

    def __init__(self, answers):
        outer = self
        self.answers = list(answers)
        self.asked = 0

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def do_GET(self):
                status, text = outer.answers[min(outer.asked, len(outer.answers) - 1)]
                outer.asked += 1
                body = text.encode()
                self.send_response(status)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}/hetzner/v1/metadata/instance-id"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def stop(self):
        self.server.shutdown()
        self.server.server_close()

    def ask(self, target=None):
        """(what `own_target` returns or its error, the waits between tries)."""
        waits = []
        try:
            return decider.own_target(dict(CFG, target=target, target_url=self.url), wait=waits.append), waits
        except RuntimeError as error:
            return error, waits
        finally:
            self.stop()


def case_own_target():
    """D103: without a `target` the decider reads its own id from the
    metadata service, tries again while that does not answer, and moves
    the address to that id."""
    service = Metadata([(503, "starting"), (503, "starting"), (200, "4711\n")])
    got, waits = service.ask()
    world, d = make({"addresses": ["203.0.113.10"], "target": got})
    world.run(d, 6)
    ok = got == "4711" and service.asked == 3 and waits == [decider.TARGET_WAIT] * 2 and world.points["203.0.113.10"] == json.dumps({"target": "4711"})
    result("own-target-read-from-the-metadata-service", ok, f"got {got!r} after {service.asked} requests; points {world.points}")


def case_own_target_control():
    """Control: a `target` that is set wins and nobody is asked; a service
    that never answers, or answers no name, is an error that names the
    way out, after TARGET_TRIES tries."""
    service = Metadata([(200, "4711")])
    got, _ = service.ask(target="102")
    result("control-a-set-target-wins", got == "102" and service.asked == 0, f"got {got!r}, {service.asked} requests")
    for name, answers in (("down", [(503, "starting")]), ("no-name", [(200, "<html>not an id</html>")]), ("empty", [(200, "")])):
        service = Metadata(answers)
        got, waits = service.ask()
        ok = isinstance(got, RuntimeError) and service.asked == decider.TARGET_TRIES and len(waits) == decider.TARGET_TRIES - 1 and "set 'target'" in str(got) and service.url in str(got)
        result(f"control-metadata-{name}-is-an-error", ok, f"{got} ({service.asked} requests)")
    # nobody listens at all
    service = Metadata([(200, "4711")])
    service.stop()
    got, _ = service.ask()
    result("control-metadata-unreachable-is-an-error", isinstance(got, RuntimeError), f"{got}")


def with_primary(change=None):
    """This candidate holds the lock, the primary has the address."""
    world, d = make({"addresses": ["203.0.113.10"], "primary": dict(PRIMARY, **(change or {})), "local_health": [["front"]]})
    world.run(d, 10, between=lambda: world.others_vote(True))
    return world, d


def points(world):
    return json.loads(world.points["203.0.113.10"])["target"]


def fail_over(world, d):
    world.primary_up = False
    world.run(d, 10, between=lambda: world.others_vote(False))


def case_primary_rests():
    """D219: while the primary is well nothing moves and nothing serves."""
    world, d = with_primary()
    data = world.lock["data"]
    ok = points(world) == "101" and world.count("move") == 0 and world.anchor_state in (None, "released") and data.get("placedOn") == "gate"
    result("primary-well-nothing-moves", ok, f"points {points(world)} anchor {world.anchor_state} lock {data}")


def case_primary_down():
    """Two of three see it down: the holder serves, and the lock says so."""
    world, d = with_primary()
    fail_over(world, d)
    data = world.lock["data"]
    result("primary-down-moves-here", points(world) == "102" and d.anchor.state == "held" and data["serving"] == "standby" and data["placedOn"] == "me", f"points {points(world)} lock {data}")


def case_primary_down_alone():
    """Control: the holder alone sees it down (its own network): no move.
    Nor on votes that no longer change."""
    world, d = with_primary()
    world.primary_up = False
    world.run(d, 60, between=lambda: world.others_vote(True))
    alone = world.count("move")
    world.primary_up = True
    world.run(d, 5, between=lambda: world.others_vote(True))
    world.primary_up = False
    world.others_vote(False, seconds=1)
    world.run(d, 60)
    result("control-one-vote-moves-nothing", alone == 0 and world.count("move") == 0, f"alone {alone}, with stale votes {world.count('move')}")


def case_primary_blip():
    """A restart of the primary's front (4 s) moves nothing."""
    world, d = with_primary()
    world.primary_up = False
    world.run(d, 2, between=lambda: world.others_vote(False, seconds=2))
    world.primary_up = True
    world.run(d, 20, between=lambda: world.others_vote(True, seconds=2))
    result("primary-blip-moves-nothing", world.count("move") == 0, f"moves {world.count('move')}")


def returning(change=None, healthy=700, request=None):
    world, d = with_primary(change)
    fail_over(world, d)
    if request:
        world.bump(dict(world.lock["data"], request=request))
    world.primary_up = True
    start = world.now
    world.run(d, healthy // 2, between=lambda: world.others_vote(True, seconds=int(world.now - start)))
    return world, d


def case_primary_returns():
    """Back after ten healthy minutes, and this machine rests again."""
    early, _ = returning(healthy=580)
    late, d = returning(healthy=640)
    data = late.lock["data"]
    ok = points(early) == "102" and points(late) == "101" and d.anchor.state == "released" and data["serving"] == "primary" and data["placedOn"] == "gate"
    result("primary-returns-after-ten-minutes", ok, f"at 580 s {points(early)}, at 640 s {points(late)}, lock {data}")


def case_primary_returns_control():
    """Control: not with `return_auto` off, until it is asked for."""
    manual, _ = returning({"return_auto": False}, healthy=2000)
    asked, _ = returning({"return_auto": False}, healthy=20, request="primary")
    ok = points(manual) == "102" and points(asked) == "101" and asked.lock["data"]["request"] == ""
    result("control-manual-return-waits-for-the-request", ok, f"manual {points(manual)}, asked {points(asked)}")


def case_primary_request_standby():
    """Planned work on a primary that is well: move, and stay."""
    world, d = with_primary()
    world.bump(dict(world.lock["data"], request="standby"))
    world.run(d, 1000, between=lambda: world.others_vote(True))
    result("request-standby-moves-and-stays", points(world) == "102" and world.count("move") == 1, f"points {points(world)} moves {world.count('move')}")


def case_primary_new_holder():
    """A standby that serves dies: the next one takes the address at once,
    from the lock's word, and does not go back to a dead primary."""
    world, d = make({"addresses": ["203.0.113.10"], "primary": PRIMARY, "local_health": [["front"]]})
    world.primary_up = False
    world.points["203.0.113.10"] = json.dumps({"target": "104"})
    world.bump({"holderIdentity": "b", "renewTime": "x", "placedOn": "b", "serving": "standby"})
    world.run(d, 20, between=lambda: world.others_vote(False, nodes=("c",)))
    result("next-standby-takes-over", points(world) == "102" and all(call[2] == "102" for call in world.calls if call[0] == "move"), f"points {points(world)}")


def case_bad_front():
    """A holder whose own front does not answer gives the lock up, after
    the time a cold start may take; one that answers keeps it."""
    world, d = with_primary()
    fail_over(world, d)
    world.front_up = False
    world.run(d, 15, between=lambda: world.others_vote(False))
    early = world.lock["data"]["holderIdentity"]
    world.run(d, 20, between=lambda: world.others_vote(False))
    released = any("release the lease" in line for line in world.lines)
    good, d2 = with_primary()
    fail_over(good, d2)
    good.run(d2, 60, between=lambda: good.others_vote(False))
    kept = not any("release the lease" in line for line in good.lines)
    result("bad-front-gives-the-lock-up", early == "me" and released and kept, f"early {early} released {released} control kept {kept}")


def case_primary_failed_return():
    """The provider refuses the move back: this machine serves on."""
    world, d = with_primary()
    fail_over(world, d)
    world.move_rc["203.0.113.10"] = 1
    world.primary_up = True
    world.run(d, 100, between=lambda: world.others_vote(True))
    world.bump(dict(world.lock["data"], request="primary"))
    world.run(d, 20, between=lambda: world.others_vote(True))
    result("failed-return-keeps-serving", points(world) == "102" and d.anchor.state == "held", f"points {points(world)} anchor {d.anchor.state}")


def main():
    for case in (
        case_primary_rests,
        case_primary_down,
        case_primary_down_alone,
        case_primary_blip,
        case_primary_returns,
        case_primary_returns_control,
        case_primary_request_standby,
        case_primary_new_holder,
        case_bad_front,
        case_primary_failed_return,
        case_parse,
        case_take_and_move,
        case_moves_together,
        case_leaving,
        case_all_bad,
        case_reassert,
        case_reassert_control,
        case_partial_move,
        case_partial_move_control,
        case_bad_output,
        case_fenced_bad_output,
        case_skew,
        case_skew_control,
        case_unhealthy_holder,
        case_unhealthy_holder_control,
        case_deadline,
        case_staged_move,
        case_staged_move_control,
        case_staged_failed_move,
        case_give_way,
        case_give_way_control,
        case_give_way_back,
        case_slow_health,
        case_slow_health_control,
        case_recheck,
        case_recheck_control,
        case_health,
        case_health_control,
        case_health_local,
        case_health_gateway_only,
        case_action_lists,
        case_fenced_backoff,
        case_fenced_backoff_control,
        case_budget,
        case_budget_control,
        case_backoff_cap,
        case_backoff_cap_control,
        case_own_target,
        case_own_target_control,
    ):
        case()
    print(f"decider: {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)


if __name__ == "__main__":
    main()
