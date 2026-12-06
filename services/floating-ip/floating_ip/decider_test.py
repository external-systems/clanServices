"""The decider's rules without a cluster (specs/floating-ip.md section 4).

    decider_test.py <dir of decider.py>

Drives `Decider.tick()` against a fake world (clock, lock, provider,
anchor). Prints one RESULT line per case; exits 1 when a case fails.
"""

import json
import sys

sys.path.insert(0, sys.argv[1])
import decider  # noqa: E402

FAILED = []

CFG = {
    "instance": "web", "node": "me", "target": "102",
    "addresses": ["203.0.113.10", "2001:db8:f00::1"],
    "entry": "web", "entry_prefixes": ["203.0.113.10/32"], "anchors": [],
    "provider": ["fake"], "hold": ["hold"], "release": ["release"],
    "lease": {"namespace": "kube-system", "name": "floating-ip-web", "duration": 15, "renew_deadline": 10, "tick": 2},
    "provider_timeout": 30, "verify_every": 300, "kubeconfig": "/dev/null",
    "release_after": 10, "healthy_for": 4, "takeover_grace": 60,
}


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
        self.anchor_up = True
        self.lines = []

    # --- the System interface ---
    def clock(self):
        return self.now

    def log(self, msg):
        self.lines.append(msg)

    def healthy(self):
        return (True, "ok") if self.ok else (False, "no path")

    def read_lease(self):
        if not self.lock_up:
            raise RuntimeError("lock unreadable")
        return json.loads(json.dumps(self.lock))

    def write_lease(self, obj, holder, placed=None):
        if obj["metadata"]["resourceVersion"] != self.lock["metadata"]["resourceVersion"]:
            return False, "conflict"
        data = obj.get("data") or {}
        if placed is not None:
            data["placedOn"] = placed
        data["holderIdentity"] = holder
        data["renewTime"] = "1970-01-01T00:00:00.000000Z"
        self.bump(data)
        return True, ""

    def provider(self, *args):
        self.calls.append(args)
        if not self.provider_up:
            return 75, "", "down"
        if args[0] == "holder":
            answer = self.points[args[1]]
            if isinstance(answer, int):
                return answer, "", "error"
            return 0, answer, ""
        if args[0] == "move":
            rc = self.move_rc.get(args[1], 0)
            if rc == 0:
                self.points[args[1]] = json.dumps({"target": args[2]})
            return rc, "", "" if rc == 0 else "refused"
        return 2, "", "usage"

    def anchor(self, action):
        self.calls.append(("anchor", action))
        return (0, "") if self.anchor_up else (1, "no link")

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
    ok = world.lock["data"]["holderIdentity"] == "me" and json.loads(world.points["203.0.113.10"])["target"] == "102" and d.anchor.held is True
    result("take-and-move", ok, f"holder {world.lock['data'].get('holderIdentity')} points {world.points}")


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
    ok = released == 0 and d.anchor.held is True and json.loads(world.points["203.0.113.10"])["target"] == "102"
    result("failed-move-keeps-entry-while-another-points-here", ok, f"releases {released} held {d.anchor.held}")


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
    system = decider.System(dict(CFG, provider=[sys.executable, "-c", "import os; print(os.environ['FLOATING_IP_DEADLINE'])"]))
    code, out, _ = system.provider()
    result("provider-deadline-below-timeout", code == 0 and out == str(CFG["provider_timeout"] - decider.DEADLINE_MARGIN), f"rc {code} out {out!r}")


def main():
    for case in (
        case_parse,
        case_take_and_move,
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
    ):
        case()
    print(f"decider: {len(FAILED)} failed")
    sys.exit(1 if FAILED else 0)


if __name__ == "__main__":
    main()
