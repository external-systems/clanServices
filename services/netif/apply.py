"""netif-apply: the one network transaction (specs/netif.md N51; the
contract's DP-N1 to DP-N6).

    netif-apply --runtime RUNTIME.json BUNDLE     apply, verify, roll back
    netif-apply --runtime RUNTIME.json --no-guard BUNDLE
    netif-apply --reconcile-dhcp                  start DHCP clients of links that appeared

BUNDLE is one store directory: ifstate.yaml, manifest.json, dhcpcd/<link>.conf,
dhcpcd-hotplug.conf. RUNTIME.json holds what belongs to the running generation
and is not network state: the mode, the timeout, the hook scripts, the override.

The decision functions are pure; `checks.netif-guard-logic` tests them.
"""

import argparse
import fcntl
import glob
import ipaddress
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time

RUN = "/run/netif"
ACTIVE = f"{RUN}/active"
STATUS_DIR = f"{RUN}/guard"
STATE = "/var/lib/netif/guard"
GCROOTS = "/nix/var/nix/gcroots"
MANIFEST_VERSION = 2


# ---------------------------------------------------------------- decisions
#
# The guard's rule (the owner's Q1, "hybrid"; DP-N1 to DP-N3):
#
#   - The deploy link and every link declared `required` are proven on
#     their own, in every transaction: each address, gateway, default
#     route and lease of theirs must answer. "Another link still works"
#     never saves a broken deploy link.
#   - Every other path (a `watched` link's gateway, default or lease, a
#     declared target) is judged before and after: a path that answered
#     just before the change, or that is new, must answer after it; a
#     path that was already down is not judged, so an outage elsewhere
#     does not block a deploy.
#   - An `exempt` link (roaming, optional) is not judged at all.
#   - A bundle that is the last good one AND the active one changed
#     nothing: when it does not verify, the fault is outside. That is
#     `unchanged-unproven`, and no failure.


class Interrupted(Exception):
    """SIGTERM during a transaction (a stop, the unit's timeout)."""


def key(o):
    return json.dumps(o, sort_keys=True)


def still_bad(bad, bundle, good):
    """A bundle that failed while the last good one passed is not tried
    again until it changes or the owner runs `netif-guard retry`."""
    return bad == bundle and good is not None and good != bundle


def decide(clean, failures, bundle, good, active=None):
    if not failures:
        return "commit" if clean else "unclean"
    if good == bundle and active == bundle:
        return "unchanged"
    if good is None or good == bundle:
        return "unverified"
    return "rollback"


def decide_after_rollback(applied, failures, leave_allowed):
    """`leave_allowed`: the owner declared that this bundle replaces the
    last good one (`guard.replaces`, O5). A rollback whose apply was not
    clean is still a rollback when the last good network answers
    (DP-N4): only "unclean AND it does not answer" has failed."""
    if not failures:
        return "bad" if applied else "bad-unclean"
    if not applied:
        return "rollback-failed"
    return "commit-unproven" if leave_allowed else "undecided"


def retry_step(outcome, pending, answers):
    """What `netif-guard-retry.timer` does (DP-N3, DP-N5). `pending`: a
    transaction left its marker and none is running (a kill). `answers`:
    a function, whether the paths of the active network answer now. A
    network that was not proven because of a fault outside is tried again
    only when that fault is gone: a retry applies the new network, and a
    retry into the same fault is one more outage for nothing."""
    if pending:
        return "recover"
    if outcome in ("undecided", "unchanged-unproven"):
        return "prove" if answers() else "wait"
    return "nothing"


def role_of(manifest, o):
    """deploy | required | watched | exempt. A target without a link is
    watched, unless it is declared required."""
    if o.get("required"):
        return "required"
    return manifest.get("roles", {}).get(o.get("dev"), "watched")


def path_obligations(manifest, targets):
    """Every path out and every target, each on its own."""
    out = []
    for g in manifest.get("gateways", []):
        out.append({"kind": "neigh", "dev": g["dev"], "address": g["address"]})
    for d in manifest.get("defaults", []):
        out.append({"kind": "default", **d})
    for lease in manifest.get("leases", []):
        out.append({"kind": "lease", **lease})
    for t in targets:
        out.append(dict(t))
    return unique(out)


def obligations(manifest, targets, before=None):
    """What the guard tests, and what it leaves out and why. `before`:
    for each path of the network that was active, whether it answered
    just before the change (key(obligation) -> bool), or "unchanged" for
    a path a boot does not judge (`boot_before`); None at the first boot,
    when every path is judged. Every entry names a netif link or a
    declared target."""
    before = before or {}
    judged, skipped = [], []
    for a in manifest.get("addresses", []):
        o = {"kind": "address", **a}
        if role_of(manifest, o) != "exempt":
            judged.append(o)
    for o in path_obligations(manifest, targets):
        role = role_of(manifest, o)
        if role == "exempt":
            skipped.append(f"exempt link, not judged: {describe(o)}")
        elif role in ("deploy", "required"):
            judged.append(o)
        elif before.get(key(o)) is False:
            skipped.append(f"down before the change, not judged: {describe(o)}")
        elif before.get(key(o)) == "unchanged":
            skipped.append(f"unchanged since the last good network, not judged at boot: {describe(o)}")
        else:
            judged.append(o)
    return unique(judged), skipped


def boot_before(good_manifest, manifest, proof):
    """The reference at a boot (R29): /run is empty, so no network is
    active, and what answered before the change cannot be asked. The
    last good network is what ran, and `proof` is what its committed run
    found. A path that the last good network had too, on a link whose
    configuration did not change (or a target with no link), is not
    judged: what it found may have gone while the machine was off, and
    nothing here changed it. A path that is new, or on a changed link, is
    judged, unless it was down at the last commit. The deploy link and
    required links are judged anyway (`obligations`)."""
    old_links = good_manifest.get("links", {})
    new_links = manifest.get("links", {})
    old_paths = {key(o) for o in path_obligations(good_manifest, good_manifest.get("targets", []))}
    before = {}
    for o in path_obligations(manifest, manifest.get("targets", [])):
        k = key(o)
        dev = o.get("dev")
        same_link = dev is None or (dev in new_links and old_links.get(dev) == new_links[dev])
        if k in old_paths and same_link:
            before[k] = "unchanged"
        elif proof.get(k) is False:
            before[k] = False
    return before


def proof_of(manifest, before, stored):
    """What a committed run proved, kept for the next boot (R29): a path
    it judged answered; a path it left out as down before did not; a path
    a boot left out as unchanged keeps what the last proof said."""
    judged, _skipped = obligations(manifest, manifest.get("targets", []), before)
    answered = {key(o) for o in judged}
    proof = {}
    for o in path_obligations(manifest, manifest.get("targets", [])):
        k = key(o)
        if k in answered:
            proof[k] = True
        elif (before or {}).get(k) is False:
            proof[k] = False
        elif k in stored:
            proof[k] = stored[k]
    return proof


def snapshot(manifest, targets, test):
    """Which paths of the active network answer now (two tries each)."""
    return {key(o): bool(test(o) or test(o)) for o in path_obligations(manifest or {}, targets)}


def unique(items):
    seen, out = set(), []
    for o in items:
        k = key(o)
        if k not in seen:
            seen.add(k)
            out.append(o)
    return out


def describe(o):
    kind = o["kind"]
    if kind == "address":
        return f"address {o['address']} is not usable on {o['dev']}"
    if kind == "default":
        return f"no IPv{o['family']} default route from {o['source']} on {o['dev']}, or its gateway does not answer"
    if kind == "lease":
        return f"no IPv{o['family']} DHCP lease with a default route on {o['dev']}, or its gateway does not answer"
    if kind == "tcp":
        return f"no answer from {o['address']} port {o['port']}"
    if kind == "ping":
        return f"no answer from {o['address']} (ping)"
    return f"no answer from {o['address']} on {o['dev']}"


def unmet(pending, test):
    """The obligations of `pending` that fail."""
    return [o for o in pending if not test(o)]


def failures_of(pending):
    return [describe(o) for o in pending]


# ------------------------------------------------------------------- probes


def run(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, **kw)


def ip_json(*args):
    out = run(["ip", "-j", *args]).stdout
    try:
        return json.loads(out or "[]")
    except ValueError:
        return []


def same_ip(a, b):
    try:
        return ipaddress.ip_address(a) == ipaddress.ip_address(b)
    except ValueError:
        return False


def neigh(address, dev):
    if ":" in address:
        return run(["ndisc6", "-q", "-1", "-r1", "-w1000", address, dev]).returncode == 0
    return run(["arping", "-q", "-c1", "-w1", "-I", dev, address]).returncode == 0


def test(o):
    kind = o["kind"]
    if kind == "address":
        want = ipaddress.ip_interface(o["address"])
        for link in ip_json("addr", "show", "dev", o["dev"]):
            for info in link.get("addr_info", []):
                if info.get("dadfailed"):
                    continue
                # duplicate address detection cannot end on a link without
                # carrier (a bridge with no port yet): that is not a fault
                if info.get("tentative") and "NO-CARRIER" not in link.get("flags", []):
                    continue
                if same_ip(info.get("local", ""), str(want.ip)) and info.get("prefixlen") == want.network.prefixlen:
                    return True
        return False
    if kind == "default":
        routes = ip_json(f"-{o['family']}", "route", "show", "default", "dev", o["dev"])
        if o["source"] == "static":
            # a static route is always there: the path works when its gateway answers
            return any(same_ip(r.get("gateway", ""), o["gateway"]) for r in routes) and neigh(o["gateway"], o["dev"])
        for r in routes:
            if r.get("protocol") != o["source"]:
                continue
            # the only learned gateways the guard asks: those of netif's own default
            if "gateway" not in r or neigh(r["gateway"], o["dev"]):
                return True
        return False
    if kind == "lease":
        flag = f"-{o['family']}"
        links = ip_json(flag, "addr", "show", "dev", o["dev"], "scope", "global", "dynamic")
        held = [i for link in links if "LOWER_UP" in link.get("flags", []) for i in link.get("addr_info", []) if not i.get("tentative")]
        if not held:
            return False
        # a way out: the lease's default, wherever it lives (a WAN's own
        # table), with its gateway answering; a lease without one is no path
        gateways = [r["gateway"] for r in ip_json(flag, "route", "show", "default", "dev", o["dev"], "table", "all", "proto", "dhcp") if "gateway" in r]
        return any(neigh(g, o["dev"]) for g in gateways)
    if kind == "neigh":
        return neigh(o["address"], o["dev"])
    if kind == "ping":
        return run(["ping", "-q", "-c1", "-W1", o["address"]]).returncode == 0
    if kind == "tcp":
        try:
            socket.create_connection((o["address"], o["port"]), timeout=1).close()
            return True
        except OSError:
            return False
    raise ValueError(kind)


def verify(pending, timeout):
    """One deadline for everything. Returns the descriptions of what failed."""
    deadline = time.monotonic() + timeout
    while True:
        pending = unmet(pending, test)
        if not pending:
            return []
        if time.monotonic() >= deadline:
            return failures_of(pending)
        time.sleep(1)


# ----------------------------------------------------------------- activate


def log(text):
    print(f"netif-apply: {text}", file=sys.stderr, flush=True)


def read_manifest(bundle):
    try:
        with open(f"{bundle}/manifest.json") as file:
            manifest = json.load(file)
    except (OSError, ValueError):
        return None
    return manifest if manifest.get("version") == MANIFEST_VERSION else None


def merge_ignore(previous, running, out):
    """The last good YAML with the ignore lists of the running generation
    added: what an owner got in the failed generation is still running and
    must not be deleted (specs/netif.md N6, N25). YAML tags pass through."""
    import yaml

    class Tagged:
        def __init__(self, tag, value):
            self.tag, self.value = tag, value

    def construct(loader, suffix, node):
        return Tagged("!" + suffix, loader.construct_scalar(node))

    def represent(dumper, item):
        return dumper.represent_scalar(item.tag, item.value)

    yaml.SafeLoader.add_multi_constructor("!", construct)
    yaml.SafeDumper.add_representer(Tagged, represent)
    with open(previous) as file:
        config = yaml.load(file, Loader=yaml.SafeLoader)
    with open(running) as file:
        live = yaml.load(file, Loader=yaml.SafeLoader)
    ignore = (live.get("parameters") or {}).get("ignore") or {}
    kept = config.setdefault("parameters", {}).setdefault("ignore", {})
    for key, entries in ignore.items():
        have = kept.get(key) or []
        kept[key] = have + [entry for entry in entries if entry not in have]
    with open(out, "w") as file:
        yaml.dump(config, file, Dumper=yaml.SafeDumper)


def unit(template, dev):
    return run(["systemd-escape", f"--template={template}", "--", dev]).stdout.strip()


def content(path):
    try:
        with open(path, "rb") as file:
            return file.read()
    except OSError:
        return None


def read_json(path):
    """A JSON object from a file, or None when there is none."""
    try:
        with open(path) as file:
            data = json.load(file)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def write_json(path, data):
    tmp = f"{path}.new"
    with open(tmp, "w") as file:
        json.dump(data, file, sort_keys=True)
    os.replace(tmp, path)


def confs(bundle):
    if not bundle:
        return {}
    return {os.path.basename(p)[: -len(".conf")]: p for p in glob.glob(f"{bundle}/dhcpcd/*.conf")}


def systemctl(*args):
    return subprocess.run(["systemctl", *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode


def reconcile_dhcp(old, new):
    """The DHCP clients follow the active bundle. A client whose file did
    not change is never stopped (S1)."""
    old_confs, new_confs = confs(old), confs(new)
    for dev, conf in sorted(new_confs.items()):
        if not os.path.exists(f"/sys/class/net/{dev}"):
            continue
        name = unit("netif-dhcpcd@.service", dev)
        if dev in old_confs and content(old_confs[dev]) != content(conf):
            # blocking: its ExecStopPost flushes the old lease first
            systemctl("stop", name)
        systemctl("start", "--no-block", name)
    for dev in sorted(set(old_confs) - set(new_confs)):
        systemctl("stop", unit("netif-dhcpcd@.service", dev))
    manifest = read_manifest(new) or {}
    prefixes = manifest.get("hotplug", [])
    changed = bool(old) and content(f"{old}/dhcpcd-hotplug.conf") != content(f"{new}/dhcpcd-hotplug.conf")
    for dev in sorted(os.listdir("/sys/class/net")):
        if dev in new_confs or not any(dev.startswith(p) for p in prefixes):
            continue
        name = unit("netif-hotplug@.service", dev)
        if changed:
            systemctl("stop", name)
        systemctl("start", "--no-block", name)


def set_active(bundle):
    os.makedirs(RUN, exist_ok=True)
    tmp = f"{ACTIVE}.new"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    os.symlink(bundle, tmp)
    os.replace(tmp, ACTIVE)


def readlink(path):
    try:
        return os.readlink(path)
    except OSError:
        return None


def ra_off_undeclared(runtime):
    """A link that exists before systemd-sysctl runs and that nobody
    declares keeps the kernel's accept_ra = 1: `default` cannot reach it
    and the RA keys have no glob (specs/netif.md N47, N51). Turn it off.
    Skipped: the links of the IfState configuration (IfState writes
    their keys) and the links of every registry owner (iwd, Tailscale,
    a dock), which handle router advertisements themselves."""
    spec = runtime.get("raOff")
    if not spec:
        return
    keep = []
    for regex in spec.get("keep", []):
        try:
            keep.append(re.compile(regex))
        except re.error:
            pass
    declared = set(spec.get("declared", []))
    for dev in sorted(os.listdir("/sys/class/net")):
        if dev == "lo" or dev in declared or any(regex.search(dev) for regex in keep):
            continue
        path = f"/proc/sys/net/ipv6/conf/{dev}/accept_ra"
        try:
            with open(path) as file:
                if file.read().strip() == "0":
                    continue
            with open(path, "w") as file:
                file.write("0\n")
            log(f"{dev} is declared by nobody: router advertisements off")
        except OSError:
            pass


def activate(bundle, runtime, running=None):
    """The one function for apply and rollback. Returns "clean"."""
    yaml_path = f"{bundle}/ifstate.yaml"
    if running and running != bundle:
        merged = f"{STATUS_DIR}/rollback.yaml"
        try:
            merge_ignore(yaml_path, f"{running}/ifstate.yaml", merged)
            yaml_path = merged
        except Exception as error:  # the rollback matters more than the ignore lists
            log(f"could not add the running ignore lists ({error}); applying {yaml_path} as it is")
    ra_off_undeclared(runtime)
    for hook in runtime.get("preApply", []):
        subprocess.run([hook])
    rc = subprocess.run(["ifstatecli", "--config", yaml_path, "apply"]).returncode
    if rc != 0:
        log(f"ifstatecli apply of {bundle} exited {rc}")
    old = readlink(ACTIVE)
    set_active(bundle)
    reconcile_dhcp(old, bundle)
    if runtime.get("dnsApply"):
        subprocess.run([runtime["dnsApply"]])
    manifest = read_manifest(bundle) or {}
    missing = [dev for dev in manifest.get("physical", []) if not os.path.exists(f"/sys/class/net/{dev}")]
    if missing:
        log(f"declared physical links missing after IfState apply: {' '.join(missing)}")
    guests_ok = True
    if runtime.get("guestCheck"):
        guests_ok = subprocess.run([runtime["guestCheck"]]).returncode == 0
    return rc == 0 and not missing and guests_ok


# -------------------------------------------------------------- transaction


def write_status(outcome, bundle, good, failures, failures_good=None):
    os.makedirs(STATUS_DIR, exist_ok=True)
    status = {
        "outcome": outcome,
        "bundle": bundle,
        "good": good,
        "active": readlink(ACTIVE),
        "failed": failures,
        "failedWithLastGood": failures_good or [],
        "time": int(time.time()),
    }
    tmp = f"{STATUS_DIR}/status.json.new"
    with open(tmp, "w") as file:
        json.dump(status, file)
    os.replace(tmp, f"{STATUS_DIR}/status.json")


def symlink(target, path):
    tmp = f"{path}.new"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    os.symlink(target, tmp)
    os.replace(tmp, path)


def transaction(bundle, runtime, guard_on):
    mode = runtime.get("mode", "default")
    timeout = runtime.get("timeout", 45)
    state = f"{STATE}/{mode}"
    os.makedirs(state, exist_ok=True)
    os.makedirs(STATUS_DIR, exist_ok=True)
    manifest = read_manifest(bundle)
    if manifest is None:
        log(f"{bundle} has no manifest this program reads")
        return 1
    good = readlink(f"{state}/good")
    if good is not None and read_manifest(good) is None:
        log(f"the last good bundle {good} has no manifest this program reads; it counts as none")
        good = None
    bad = (content(f"{state}/bad") or b"").decode().strip()
    pending_mark = f"{state}/pending"
    next_step = "(specs/netif.md N25)"

    if not guard_on:
        clean = activate(bundle, runtime)
        write_status("unguarded", bundle, good, [])
        return 0 if clean else 1

    # DP-N5: a stop, the unit's timeout (both SIGTERM) or a kill must end
    # on the last good network. The marker is on disk before the first
    # apply; SIGTERM rolls back here; a run that finds the marker (after a
    # kill, a power loss, a reboot) puts the last good network back first.
    def on_term(_signum, _frame):
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        raise Interrupted()

    signal.signal(signal.SIGTERM, on_term)
    left = (content(pending_mark) or b"").decode().strip()
    if left:
        log(f"the last transaction was interrupted while {left} was applied and not proven")
        if good is not None and readlink(ACTIVE) != good:
            log(f"recovery: applying the last good network first: {good}")
            activate(good, runtime, running=left if read_manifest(left) is not None else None)

    # DP-N2: what answers now, on the network that is active, is the
    # reference for every watched path, also for the rollback's checks.
    # At a boot nothing is active: the last good proof is (R29).
    prior = readlink(ACTIVE)
    prior_manifest = read_manifest(prior) if prior else None
    proof_file = f"{state}/proof.json"
    stored = read_json(proof_file)
    if prior_manifest is not None:
        before = snapshot(prior_manifest, prior_manifest.get("targets", []), test)
        log(f"before the change: {sum(before.values())} of {len(before)} paths of the active network answer")
    elif good is not None and stored is not None:
        before = boot_before(read_manifest(good), manifest, stored)
        prior = good
        log(f"at boot: the reference is the last good network {good} and its proof; {sum(1 for v in before.values() if v == 'unchanged')} unchanged path(s) are not judged")
    else:
        before = None
        log("first boot: no last good proof, every path is judged")
    stored = stored or {}

    def remember(which, proven):
        """Keep what a committed run proved for the next boot."""
        write_json(proof_file, proof_of(which, before, stored) if proven else {})

    def check(which):
        judged, skipped = obligations(which, which.get("targets", []), before)
        for line in skipped:
            log(line)
        return verify(judged, timeout)

    if still_bad(bad, bundle, good):
        activate(good, runtime, running=bundle)
        fail = check(read_manifest(good))
        write_status("still-rolled-back", bundle, good, [], fail)
        log(f"still-rolled-back. {bundle} failed before while the last good network passed; it is not tried again. The last good network is applied{'' if not fail else ' (and: ' + '; '.join(fail) + ')'}. Deploy a corrected configuration, or try this one again: netif-guard retry {next_step}")
        return 1

    with open(pending_mark, "w") as file:
        file.write(bundle + "\n")
    write_status("pending", bundle, good, [])
    try:
        code = guarded(bundle, runtime, manifest, good, state, mode, check, prior, remember)
    except Interrupted:
        log("interrupted (SIGTERM) during the transaction")
        if good is not None and good != bundle:
            applied = activate(good, runtime, running=bundle)
            write_status("interrupted-rolled-back", bundle, good, ["the transaction was interrupted"])
            log(f"interrupted-rolled-back. The last good network {good} is applied{'' if applied else ' (the apply was not clean, see above)'}; it was not verified, there was no time {next_step}")
            if applied:
                os.unlink(pending_mark)
        else:
            write_status("interrupted", bundle, good, ["the transaction was interrupted"])
            log(f"interrupted. There is no other last good network to go back to; the network stays as applied, unproven {next_step}")
        return 1
    if os.path.exists(pending_mark):
        os.unlink(pending_mark)
    return code


def guarded(bundle, runtime, manifest, good, state, mode, check, prior, remember):
    next_step = "(specs/netif.md N25)"

    def record_good():
        symlink(bundle, f"{state}/good")
        symlink(bundle, f"{GCROOTS}/netif-guard-{mode}-good")
        if os.path.exists(f"{state}/bad"):
            os.unlink(f"{state}/bad")

    def mark_bad():
        with open(f"{state}/bad", "w") as file:
            file.write(bundle + "\n")

    clean = activate(bundle, runtime)
    fail = check(manifest)
    step = decide(clean, fail, bundle, good, prior)
    if step == "commit":
        record_good()
        remember(manifest, True)
        write_status("committed", bundle, bundle, [])
        log(f"committed. Every address, default route, gateway and target that {bundle} must prove answers")
        return 0
    if step == "unclean":
        write_status("unclean", bundle, good, [])
        log(f"unclean. Gateways and targets answer, but the apply was not clean (see above); {bundle} is not recorded as good and nothing was rolled back {next_step}")
        return 1
    if step == "unchanged":
        # DP-N3: a deploy that does not change the network never fails
        # because of the network
        write_status("unchanged-unproven", bundle, good, fail)
        log(f"unchanged-unproven. {'; '.join(fail)}. This network was proven before and nothing in it changed: the fault is outside this machine's configuration. Not a failure; `netif-guard-retry.timer` proves it again")
        return 0
    if step == "unverified":
        write_status("unverified", bundle, good, fail)
        why = "it is the last good one, applied over another network" if good == bundle else "there is no earlier network configuration"
        log(f"unverified. {'; '.join(fail)}. Nothing is rolled back: {why}. The network stays as applied {next_step}")
        return 1

    log(f"{'; '.join(fail)}. Applying the last good network: {good}")
    applied = activate(good, runtime, running=bundle)
    # DP-N4: verify also after an apply that was not clean: a rollback
    # that works is a rollback
    fail_good = check(read_manifest(good))
    leave = runtime.get("replaces")
    step = decide_after_rollback(applied, fail_good, leave is not None and leave == good)
    if step in ("bad", "bad-unclean"):
        mark_bad()
        if step == "bad":
            write_status("rolled-back", bundle, good, fail)
            log(f"rolled-back. With this generation: {'; '.join(fail)}. The last good network answers and stays applied. This generation's network is marked bad and is not tried again until it changes. Deploy a corrected configuration, or: netif-guard retry {next_step}")
        else:
            write_status("rolled-back-unclean", bundle, good, fail)
            log(f"rolled-back-unclean. With this generation: {'; '.join(fail)}. The apply of the last good network was not clean (see above), and the last good network answers: it stays applied. This generation's network is marked bad and is not tried again until it changes {next_step}")
        return 1
    if step == "undecided":
        write_status("undecided", bundle, good, fail, fail_good)
        log(f"undecided. With this generation: {'; '.join(fail)}. With the last good network too: {'; '.join(fail_good)}. The last good network stays applied. `netif-guard-retry.timer` tries again when the fault outside may be gone (or: systemctl restart ifstate.service). For a planned move away from the last good network set clanServices.netif.guard.replaces = \"{good}\" {next_step}")
        return 1
    if step == "commit-unproven":
        log(f"With this generation: {'; '.join(fail)}. With the last good network too: {'; '.join(fail_good)}. 'guard.replaces' names the last good network, so this generation's network is applied and recorded WITHOUT PROOF")
        activate(bundle, runtime, running=good)
        record_good()
        # nothing of it was proven: the next boot judges its changed links
        remember(manifest, False)
        write_status("committed-unproven", bundle, bundle, fail, fail_good)
        log(f"committed-unproven. {bundle} replaces {good}. The override is used up: remove 'clanServices.netif.guard.replaces' {next_step}")
        return 0
    write_status("rollback-failed", bundle, good, fail, fail_good)
    log(f"rollback-failed. With this generation: {'; '.join(fail)}. IfState could not apply the last good network {good} cleanly and it does not answer: {'; '.join(fail_good)}. The network is in the state above {next_step}")
    return 1


def retry(runtime):
    """One round of the retry timer. The caller holds the lock: no
    transaction is running. True: restart ifstate.service."""
    state = f"{STATE}/{runtime.get('mode', 'default')}"
    pending = (content(f"{state}/pending") or b"").decode().strip()
    try:
        with open(f"{STATUS_DIR}/status.json") as file:
            outcome = json.load(file).get("outcome")
    except (OSError, ValueError):
        outcome = None

    def answers():
        active = read_manifest(readlink(ACTIVE) or "")
        if active is None:
            return False
        judged, _skipped = obligations(active, active.get("targets", []))
        return not verify(judged, min(runtime.get("timeout", 45), 10))

    step = retry_step(outcome, pending, answers)
    if step == "recover":
        log(f"retry: a transaction was killed while {pending} was applied and not proven; starting ifstate.service, which puts the last good network back first")
    elif step == "prove":
        log(f"retry: the last run ended {outcome} and the active network answers again; starting ifstate.service to prove this generation's network")
    elif step == "wait":
        log(f"retry: the last run ended {outcome} and the active network still does not answer; nothing is applied")
    return step in ("recover", "prove")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime")
    parser.add_argument("--no-guard", action="store_true")
    parser.add_argument("--reconcile-dhcp", action="store_true")
    parser.add_argument("--retry", action="store_true")
    parser.add_argument("bundle", nargs="?")
    args = parser.parse_args()
    os.makedirs(RUN, exist_ok=True)
    if args.retry:
        with open(args.runtime) as file:
            runtime = json.load(file)
        with open(f"{RUN}/lock", "w") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return 0
            again = retry(runtime)
        if again:
            systemctl("reset-failed", "ifstate.service")
            return systemctl("restart", "--no-block", "ifstate.service")
        return 0
    with open(f"{RUN}/lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args.reconcile_dhcp:
            active = readlink(ACTIVE)
            if active:
                reconcile_dhcp(active, active)
            return 0
        with open(args.runtime) as file:
            runtime = json.load(file)
        return transaction(os.path.realpath(args.bundle), runtime, not args.no_guard)


if __name__ == "__main__":
    sys.exit(main())
