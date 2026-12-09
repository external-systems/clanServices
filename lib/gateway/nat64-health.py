# The NAT64 gateway's health check (specs/gateway.md G23, G24, §3.5:
# stability over fast failover).
#
# Every second it pings each target through the gateway's own translator
# (the target's IPv4 address inside pool6). A round is good when `quorum`
# targets answer. Hysteresis on both sides, over windows of rounds, so a
# lossy gateway cannot hide behind a lucky round:
#   - down: half of the last 2 x `down` rounds are bad. A dead upstream
#     is withdrawn after `down` rounds, a lossy one soon after. The
#     beacon is withdrawn (hosts file emptied, unit stopped), so a
#     client's query is refused at once;
#   - up: the last `up` rounds hold at most 5 % bad ones. A clean
#     recovery comes back after `up` rounds; one lucky ping never does.
# The state is written to a file (state, since, the last round): a
# restart of this unit alone (a deploy) resumes a state younger than
# `resume` seconds, and the monitoring probe reads it (G18). A
# reboot starts from cold. While up, every round checks that the beacon
# runs; a beacon that does not stay up is started again at most every
# BEACON_RETRY seconds and logged once a minute (round G11).
#
# pool4 (specs/gateway.md §3.4, §3.5): every POOL_EVERY rounds the check
# reads pool4's ranges and Jool's counters: its BIB entries (the ports it
# holds, all protocols together) and its sessions. Never the BIB tables
# themselves: near a full pool that dump is slowest exactly when the
# band matters (review 2026-12-08, E12). The use it logs is the held
# ports against the smallest protocol's ports: an upper bound for each
# protocol, so a band is logged early, never late (50, 80, 95 %). A
# read that fails is logged. A full pool4 never withdraws the beacon:
# that would move every client to the other gateway and fill that one.
import collections
import ipaddress
import json
import os
import subprocess
import sys
import time

config = json.load(open(sys.argv[1]))
POOL = ipaddress.IPv6Network(config["pool6"])
TARGETS = [ipaddress.IPv4Address(target) for target in config["targets"]]
QUORUM = min(int(config["quorum"]), len(TARGETS))
DOWN = int(config["down"])
UP = int(config["up"])
RESUME = float(config["resume"])
FIRST_ID = int(config.get("firstId", 1000))
SOURCE = config["source"]
HOSTS = config["hosts"]
STATE = config["state"]
BEACON = config["beacon"]
JOOL = ["ip", "netns", "exec", config["netns"], "jool", "-i", "default"]
POOL_EVERY = 10
# The namespace's default-deny table (specs/gateway.md): a
# gateway without it is not healthy. The Jool unit loads it; the check
# asks for that at most every GUARD_RETRY seconds.
GUARD = ["ip", "netns", "exec", config["netns"], "nft", "list", "table", "inet", config["guard"]]
RESTART = config["restart"]
GUARD_RETRY = 60
BANDS = [50, 80, 95]
BEACON_RETRY = 10


def embed(ipv4):
    return ipaddress.IPv6Address(int(POOL.network_address) | int(ipv4))


# RFC 7050: ipv4only.arpa names the /96 with these two addresses
RECORDS = "".join(f"{embed(ipaddress.IPv4Address(known))} ipv4only.arpa\n" for known in ["192.0.0.170", "192.0.0.171"])


def answering(targets):
    """The targets that answer one ping, asked at once: a round lasts
    about a second, however many targets there are. A ping that hangs
    is killed and counts as no answer."""
    pings = {
        # DP-G2: one fixed ICMP id per target (`-e`). The check then
        # holds one mapping per target for good and refreshes it every
        # second: it never needs a free id, so a full ICMP pool cannot
        # make a healthy gateway look sick.
        target: subprocess.Popen(["ping", "-c1", "-W1", "-I", SOURCE, "-e", str(FIRST_ID + index), str(embed(target))], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for index, target in enumerate(targets)
    }
    alive = []
    for target, ping in pings.items():
        try:
            if ping.wait(timeout=3) == 0:
                alive.append(str(target))
        except subprocess.TimeoutExpired:
            ping.kill()
            ping.wait()
    return alive


def lines(command):
    """The non-empty lines a command prints, or None when it fails or hangs."""
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=5)
    except subprocess.TimeoutExpired:
        return None
    if done.returncode != 0:
        return None
    return [line for line in done.stdout.splitlines() if line.strip()]


def pool4():
    """pool4's ports per protocol, the ports Jool holds (its BIB entries,
    every protocol) and its sessions, from Jool's counters. None when
    Jool does not answer."""
    ports = {}
    for proto in ["tcp", "udp", "icmp"]:
        ranges = lines([*JOOL, "pool4", "display", f"--{proto}", "--csv", "--no-headers"])
        if ranges is None:
            return None
        ports[proto] = 0
        # Jool 4.1: Mark,Protocol,Address,Min port,Max port,Iterations,Iterations fixed
        for entry in ranges:
            fields = entry.split(",")
            try:
                ports[proto] += int(fields[4]) - int(fields[3]) + 1
            except (ValueError, IndexError):
                continue
    stats = lines([*JOOL, "stats", "display", "--all", "--csv", "--no-headers"])
    if stats is None:
        return None
    counters = {}
    for entry in stats:
        name, _, value = entry.partition(",")
        if value.strip().isdigit():
            counters[name] = int(value)
    if "JSTAT_BIB_ENTRIES" not in counters:
        return None
    held = counters["JSTAT_BIB_ENTRIES"]
    smallest = min(ports.values())
    return {
        "ports": ports,
        "held": held,
        "sessions": counters.get("JSTAT_SESSIONS"),
        # held against the smallest protocol: no protocol uses more
        "percent": round(100 * held / smallest, 1) if smallest else None,
    }


def guard():
    """The guard as it is loaded: None when a chain is missing, else the
    packets its two counters dropped (0 on a sound gateway)."""
    shown = lines(GUARD)
    if shown is None or not any("hook prerouting" in line for line in shown) or not any("hook postrouting" in line for line in shown):
        return None
    dropped = {}
    for line in shown:
        for name in ["guard-leftover", "guard-leaving"]:
            if f'comment "{name}"' in line and "packets" in line:
                dropped[name] = int(line.split("packets")[1].split()[0])
    return dropped


def band(usage):
    """The highest band the use of pool4 may have reached, 0 for none."""
    worst = usage["percent"] or 0
    return max((limit for limit in BANDS if worst >= limit), default=0)


def write(content):
    with open(HOSTS + ".new", "w") as file:
        file.write(content)
    os.replace(HOSTS + ".new", HOSTS)


def beacon(action):
    try:
        return subprocess.run(["systemctl", action, BEACON], capture_output=True, timeout=10).returncode == 0
    except subprocess.TimeoutExpired:
        return False


def save(state, since, alive, good, bad, usage, beacon_starts, guarded):
    """The state for a restart and for an exporter, replaced whole.
    good: good rounds of the last `up`; bad: bad rounds of the last 2 x `down`."""
    record = {
        "state": state,
        "since": since,
        "written": time.time(),
        "answered": alive,
        "targets": [str(target) for target in TARGETS],
        "good_of_last_up": good,
        "bad_of_last_2down": bad,
        # pool4's ports, the ports held and the sessions (G4), from
        # Jool's counters every POOL_EVERY rounds
        "pool4": usage,
        # the namespace's guard: loaded, and what it dropped
        "guard": guarded is not None,
        "guard_dropped": guarded,
        # starts of a beacon that did not stay up, since the last up
        "beacon_restarts": beacon_starts,
    }
    with open(STATE + ".new", "w") as file:
        json.dump(record, file)
    os.replace(STATE + ".new", STATE)


def resumed():
    """'up' when the last run left 'up' less than RESUME seconds ago."""
    try:
        with open(STATE) as file:
            record = json.load(file)
        if record["state"] == "up" and time.time() - float(record["written"]) < RESUME:
            return "up", float(record["since"])
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return "unknown", time.time()


def main():
    state, since = resumed()
    rounds = collections.deque(maxlen=max(2 * DOWN, UP))  # True: a good round
    usage, shown, count, unread = None, None, 0, False
    restarts, tried, told = 0, 0.0, 0.0
    guarded, asked = {}, None
    if state == "up":
        write(RECORDS)
        beacon("start")
        print(f"nat64-health: resumed up (since {time.ctime(since)}), beacon up")
    else:
        write("")
    while True:
        started = time.monotonic()
        if count % POOL_EVERY == 0:
            read = pool4()
            if read is None:
                # E12: a read that fails is said once, not hidden
                if not unread:
                    print("nat64-health: pool4 and Jool's counters could not be read; the last use stays in the state file")
                unread = True
            else:
                unread = False
                usage = read
                now = band(usage)
                if now != shown:
                    ports = ", ".join(f"{proto} {number}" for proto, number in usage["ports"].items())
                    level = f"{now} % or more of a protocol's ports may be held" if now else f"below {BANDS[0]} % of every protocol's ports"
                    print(f"nat64-health: pool4 {level} ({usage['held']} ports held of {ports}; {usage['sessions']} sessions); the beacon stays")
                    shown = now
            was, guarded = guarded, guard()
            if guarded is None:
                if was is not None:
                    print(f"nat64-health: the namespace's table inet {config['guard']} is not loaded: the gateway is not healthy; {RESTART} is asked to load it")
                # the Jool unit loads the guard first; asked without waiting
                if asked is None or time.monotonic() - asked >= GUARD_RETRY:
                    subprocess.run(["systemctl", "--no-block", "restart", RESTART], capture_output=True, timeout=10, check=False)
                    asked = time.monotonic()
            elif was is None:
                print(f"nat64-health: the namespace's table inet {config['guard']} is loaded again")
        count += 1
        alive = answering(TARGETS)
        rounds.append(len(alive) >= QUORUM and guarded is not None)
        recent = list(rounds)[-2 * DOWN:]
        bad = recent.count(False)
        last = list(rounds)[-UP:]
        healthy = len(last) == UP and last.count(False) <= UP // 20
        if state != "down" and bad >= DOWN:
            write("")
            beacon("stop")
            state, since = "down", time.time()
            rounds.clear()
            why = f"fewer than {QUORUM} of {len(TARGETS)} targets answer" if guarded is not None else "the namespace's guard is not loaded"
            print(f"nat64-health: {bad} of the last {len(recent)} rounds bad ({why}), beacon withdrawn")
        elif state != "up" and healthy:
            write(RECORDS)
            beacon("start")
            state, since = "up", time.time()
            restarts, told = 0, 0.0
            print(f"nat64-health: {UP - last.count(False)} of the last {UP} rounds good ({len(alive)}/{len(TARGETS)} targets answer: {', '.join(alive)}), beacon up")
        elif state == "up" and time.monotonic() - tried >= BEACON_RETRY and not beacon("is-active"):
            # G14: a beacon that cannot bind dies at once; it is started
            # again every BEACON_RETRY s and logged once a minute
            write(RECORDS)
            beacon("start")
            restarts, tried = restarts + 1, time.monotonic()
            if time.monotonic() - told >= 60:
                print(f"nat64-health: the beacon was not running, started ({restarts} starts since it was last up)")
                told = time.monotonic()
        save(state, since, alive, list(rounds)[-UP:].count(True), bad, usage, restarts, guarded)
        time.sleep(max(0.0, started + 1 - time.monotonic()))


main()
