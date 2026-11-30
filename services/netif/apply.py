"""netif-apply: the one network transaction (specs/design-netif.md §3.2).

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
MANIFEST_VERSION = 1
# PROBE (review part 2): a throwaway switch for the prototypes. Absent
# file: the program behaves as on main.
PROBE = "/var/lib/netif/probe.json"


class Interrupted(Exception):
    pass


def probe_conf():
    try:
        with open(PROBE) as file:
            return json.load(file)
    except (OSError, ValueError):
        return {}


def key(o):
    return json.dumps(o, sort_keys=True)


def path_obligations(manifest, targets):
    """Every path and target on its own: no `any`."""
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


def judged(manifest, targets, conf, before):
    """PROBE rule sets.
    strict:      every path and target must answer.
    beforeafter: a path that did not answer before the switch is not
                 judged; one that answered, or is new, must answer.
    hybrid:      as beforeafter, but the paths of the deploy links are
                 always judged; links named optional are exempt."""
    rule = conf.get("rule")
    deploy = set(conf.get("deploy", []))
    optional = set(conf.get("optional", []))
    out, skipped = [], []
    for a in manifest.get("addresses", []):
        if a["dev"] not in optional:
            out.append({"kind": "address", **a})
    for o in path_obligations(manifest, targets):
        dev = o.get("dev")
        if dev in optional:
            skipped.append(f"optional: {describe(o)}")
        elif rule == "strict" or (rule == "hybrid" and dev in deploy):
            out.append(o)
        elif before.get(key(o)) is False:
            skipped.append(f"down before the switch, not judged: {describe(o)}")
        else:
            out.append(o)
    return unique(out), skipped


# ---------------------------------------------------------------- decisions


def still_bad(bad, bundle, good):
    """Row 7 (I4): a bundle that failed while the last good one passed is
    not tried again until it changes or the owner runs `netif-guard retry`."""
    return bad == bundle and good is not None and good != bundle


def decide(clean, failures, bundle, good):
    if not failures:
        return "commit" if clean else "unclean"
    if good is None or good == bundle:
        return "unverified"
    return "rollback"


def decide_after_rollback(applied, failures, leave_allowed):
    """`leave_allowed`: the owner declared that this bundle replaces the
    last good one (`guard.replaces`, O5)."""
    if not applied:
        return "rollback-failed"
    if not failures:
        return "bad"
    return "commit-unproven" if leave_allowed else "undecided"


def obligations(manifest, targets):
    """What the guard tests. Every entry names a netif link or a declared target.

    Addresses and targets must all answer. The paths out (gateways,
    defaults, DHCP leases) are grouped per family into one `any`
    obligation: the family is reachable when at least one of its declared
    paths works (N51, round 73: the guard proves reachability, not every
    path). A family with no declared path needs nothing."""
    out = []
    for a in manifest.get("addresses", []):
        out.append({"kind": "address", **a})
    paths = {4: [], 6: []}
    for g in manifest.get("gateways", []):
        paths[g.get("family", 6 if ":" in g["address"] else 4)].append({"kind": "neigh", "dev": g["dev"], "address": g["address"]})
    for d in manifest.get("defaults", []):
        paths[d["family"]].append({"kind": "default", **d})
    for lease in manifest.get("leases", []):
        paths[lease["family"]].append({"kind": "lease", **lease})
    for family in (4, 6):
        options = unique(paths[family])
        if options:
            out.append({"kind": "any", "family": family, "options": options})
    for t in targets:
        out.append(dict(t))
    return unique(out)


def unique(items):
    seen, out = set(), []
    for o in items:
        key = json.dumps(o, sort_keys=True)
        if key not in seen:
            seen.add(key)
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
    """The obligations of `pending` that fail; an `any` fails when every option fails."""
    return [o for o in pending if not (any(test(x) for x in o["options"]) if o["kind"] == "any" else test(o))]


def failures_of(pending):
    """One line per failed check; an `any` lists every option, then says no path worked."""
    out = []
    for o in pending:
        if o["kind"] == "any":
            out += [describe(x) for x in o["options"]]
            out.append(f"no IPv{o['family']} path out works ({len(o['options'])} declared)")
        else:
            out.append(describe(o))
    return out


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


def verify(manifest, targets, timeout, pending=None):
    """One deadline for everything. Returns the descriptions of what failed."""
    deadline = time.monotonic() + timeout
    if pending is None:
        pending = obligations(manifest, targets)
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
    targets = manifest.get("targets", [])
    good = readlink(f"{state}/good")
    if good is not None and read_manifest(good) is None:
        log(f"the last good bundle {good} has no manifest this program reads; it counts as none")
        good = None
    bad = (content(f"{state}/bad") or b"").decode().strip()
    next_step = "(specs/netif.md N25)"

    conf = probe_conf()
    pending_mark = f"{state}/pending"
    if conf.get("fix5"):
        left = (content(pending_mark) or b"").decode().strip()
        if left:
            log(f"PROBE fix5: the last transaction was interrupted while {left} was applied and not proven; this run proves or rolls back")

        def on_term(_signum, _frame):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            raise Interrupted()

        signal.signal(signal.SIGTERM, on_term)

    def check(which, which_targets):
        if conf.get("rule") in ("strict", "beforeafter", "hybrid"):
            todo, skipped = judged(which, which_targets, conf, before)
            for line in skipped:
                log(f"PROBE {line}")
            return verify(which, which_targets, timeout, todo)
        return verify(which, which_targets, timeout)

    before = {}
    prior = readlink(ACTIVE)
    if conf.get("rule") in ("beforeafter", "hybrid") and prior:
        prior_manifest = read_manifest(prior) or {}
        for o in path_obligations(prior_manifest, prior_manifest.get("targets", [])):
            before[key(o)] = test(o) or test(o)
        log(f"PROBE before the switch: {sum(before.values())} of {len(before)} paths answer")

    if not guard_on:
        clean = activate(bundle, runtime)
        write_status("unguarded", bundle, good, [])
        return 0 if clean else 1

    if still_bad(bad, bundle, good):
        activate(good, runtime, running=bundle)
        fail = check(read_manifest(good), targets)
        write_status("still-rolled-back", bundle, good, [], fail)
        log(f"still-rolled-back. {bundle} failed before while the last good network passed; it is not tried again. The last good network is applied{'' if not fail else ' (and: ' + '; '.join(fail) + ')'}. Deploy a corrected configuration, or try this one again: netif-guard retry {next_step}")
        return 1

    if conf.get("fix5"):
        with open(pending_mark, "w") as file:
            file.write(bundle + "\n")
        write_status("pending", bundle, good, [])
    try:
        return guarded(bundle, runtime, manifest, targets, good, state, mode, check, conf, prior)
    except Interrupted:
        log("PROBE fix5: SIGTERM during the transaction")
        if good is not None and good != bundle:
            applied = activate(good, runtime, running=bundle)
            write_status("interrupted-rolled-back" if applied else "interrupted", bundle, good, ["the transaction was interrupted"])
            log(f"PROBE fix5: interrupted-rolled-back. The last good network {good} is applied (clean={applied})")
            if applied:
                os.unlink(pending_mark)
        else:
            write_status("interrupted", bundle, good, ["the transaction was interrupted"])
        return 1


def guarded(bundle, runtime, manifest, targets, good, state, mode, check, conf, prior):
    next_step = "(specs/netif.md N25)"
    pending_mark = f"{state}/pending"

    def done():
        if os.path.exists(pending_mark):
            os.unlink(pending_mark)

    clean = activate(bundle, runtime)
    fail = check(manifest, targets)
    step = decide(clean, fail, bundle, good)
    if step == "unverified" and conf.get("nochange_ok") and good == bundle and prior == bundle:
        done()
        write_status("unchanged-unproven", bundle, good, fail)
        log(f"PROBE unchanged-unproven. {'; '.join(fail)}. This network was proven before and nothing in it changed: the fault is outside. Not a failure")
        return 0
    done()
    if step == "commit":
        symlink(bundle, f"{state}/good")
        symlink(bundle, f"{GCROOTS}/netif-guard-{mode}-good")
        if os.path.exists(f"{state}/bad"):
            os.unlink(f"{state}/bad")
        write_status("committed", bundle, bundle, [])
        log(f"committed. Every address, default route, gateway and target of {bundle} answers")
        return 0
    if step == "unclean":
        write_status("unclean", bundle, good, [])
        log(f"unclean. Gateways and targets answer, but the apply was not clean (see above); {bundle} is not recorded as good and nothing was rolled back {next_step}")
        return 1
    if step == "unverified":
        write_status("unverified", bundle, good, fail)
        why = "it is the last good one" if good == bundle else "there is no earlier network configuration"
        log(f"unverified. {'; '.join(fail)}. Nothing is rolled back: {why}. The network stays as applied {next_step}")
        return 1

    log(f"{'; '.join(fail)}. Applying the last good network: {good}")
    applied = activate(good, runtime, running=bundle)
    fix2 = bool(conf.get("fix2"))
    fail_good = check(read_manifest(good), targets) if applied or fix2 else ["the rollback apply failed"]
    leave = runtime.get("replaces")
    step = decide_after_rollback(applied or (fix2 and not fail_good), fail_good, leave is not None and leave == good)
    if step == "bad":
        with open(f"{state}/bad", "w") as file:
            file.write(bundle + "\n")
        write_status("rolled-back" if applied else "rolled-back-unclean", bundle, good, fail)
        if not applied:
            log("PROBE fix2: rolled-back-unclean. The rollback apply was not clean (see above), and the last good network answers")
        log(f"rolled-back. With this generation: {'; '.join(fail)}. The last good network answers and stays applied. This generation's network is marked bad and is not tried again until it changes. Deploy a corrected configuration, or: netif-guard retry {next_step}")
        return 1
    if step == "undecided":
        write_status("undecided", bundle, good, fail, fail_good)
        log(f"undecided. With this generation: {'; '.join(fail)}. With the last good network too: {'; '.join(fail_good)}. The last good network stays applied. When the fault outside is gone: systemctl restart ifstate.service. For a planned move away from the last good network set clanServices.netif.guard.replaces = \"{good}\" {next_step}")
        return 1
    if step == "commit-unproven":
        log(f"With this generation: {'; '.join(fail)}. With the last good network too: {'; '.join(fail_good)}. 'guard.replaces' names the last good network, so this generation's network is applied and recorded WITHOUT PROOF")
        activate(bundle, runtime, running=good)
        symlink(bundle, f"{state}/good")
        symlink(bundle, f"{GCROOTS}/netif-guard-{mode}-good")
        if os.path.exists(f"{state}/bad"):
            os.unlink(f"{state}/bad")
        write_status("committed-unproven", bundle, bundle, fail, fail_good)
        log(f"committed-unproven. {bundle} replaces {good}. The override is used up: remove 'clanServices.netif.guard.replaces' {next_step}")
        return 0
    write_status("rollback-failed", bundle, good, fail, fail_good)
    log(f"rollback-failed. With this generation: {'; '.join(fail)}. IfState could not apply the last good network {good}; the network is in the state above {next_step}")
    return 1


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--runtime")
    parser.add_argument("--no-guard", action="store_true")
    parser.add_argument("--reconcile-dhcp", action="store_true")
    parser.add_argument("bundle", nargs="?")
    args = parser.parse_args()
    os.makedirs(RUN, exist_ok=True)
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
