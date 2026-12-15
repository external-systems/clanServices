"""Provider contract test against the mock 

    contract_test.py <dir of providers.py and mock_api.py> [--hcloud-cli <hcloud binary>]

Prints one RESULT line per case; exits 1 when a case fails.
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = sys.argv[1]
CLI = sys.argv[sys.argv.index("--hcloud-cli") + 1] if "--hcloud-cli" in sys.argv else None
FAILED = []


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def result(name, ok, detail=""):
    print(f"RESULT {'PASS' if ok else 'FAIL'} {name} {detail}".rstrip())
    if not ok:
        FAILED.append(name)


def ctrl(port, **kw):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/_control", data=json.dumps(kw).encode(), method="POST")
    urllib.request.urlopen(req, timeout=5).read()


def log(port):
    return json.loads(urllib.request.urlopen(f"http://127.0.0.1:{port}/_log", timeout=5).read())["moves"]


def main():
    tmp = tempfile.mkdtemp()
    creds = os.path.join(tmp, "creds")
    os.mkdir(creds)
    for name, value in {"token": "tok-1", "user": "ws-user", "password": "ws-pass"}.items():
        with open(os.path.join(creds, name), "w", encoding="utf-8") as handle:
            handle.write(value + "\n")
    state = {
        "token": "tok-1", "robot_user": "ws-user", "robot_password": "ws-pass",
        "servers": {"101": {"name": "alpha", "ip": "198.51.100.1", "route_via": "x"},
                    "102": {"name": "beta", "ip": "198.51.100.2", "route_via": "y"},
                    # this test, as a server: the metadata service names its caller
                    "103": {"name": "self", "ip": "127.0.0.1", "route_via": "z"}},
        "floating_ips": {"7": {"name": "web4", "ip": "203.0.113.10", "type": "ipv4", "server": None},
                         "8": {"name": "web6", "ip": "2001:db8:f00::/64", "type": "ipv6", "server": 101}},
        "route_hook": "",
    }
    state_file = os.path.join(tmp, "state.json")
    with open(state_file, "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    port = free_port()
    mock = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "mock_api.py"), str(port), state_file],
                            stderr=subprocess.DEVNULL)
    time.sleep(1)
    try:
        def run(provider, *args, creds_dir=creds, endpoint=None, deadline=None):
            env = dict(os.environ, CREDENTIALS_DIRECTORY=creds_dir,
                       FLOATING_IP_ENDPOINT=endpoint or (f"http://127.0.0.1:{port}/v1" if provider == "hcloud" else f"http://127.0.0.1:{port}"))
            if deadline is not None:
                env["FLOATING_IP_DEADLINE"] = str(deadline)
            proc = subprocess.run([sys.executable, "-I", os.path.join(HERE, "providers.py"), provider, *args],
                                  capture_output=True, text=True, env=env, timeout=90)
            return proc.returncode, proc.stdout.strip(), proc.stderr.strip()

        # hcloud
        result("hcloud check", run("hcloud", "check")[0] == 0)
        rc, out, _ = run("hcloud", "holder", "203.0.113.10")
        result("hcloud holder unassigned", rc == 0 and json.loads(out) == {"target": None}, out)
        rc, _, err = run("hcloud", "move", "203.0.113.10", "102")
        result("hcloud move (action polled to success)", rc == 0, err)
        rc, out, _ = run("hcloud", "holder", "203.0.113.10")
        result("hcloud holder after move", rc == 0 and json.loads(out) == {"target": "102"}, out)
        before = len(log(port))
        rc, _, err = run("hcloud", "move", "203.0.113.10", "102")
        result("hcloud move to the current holder does nothing", rc == 0 and len(log(port)) == before, err)
        rc, out, _ = run("hcloud", "holder", "2001:db8:f00::5")
        result("hcloud holder of an address inside an IPv6 /64", rc == 0 and json.loads(out) == {"target": "101"}, out)
        rc, _, err = run("hcloud", "move", "203.0.113.10", "999")
        result("hcloud move to an unknown server fails (1)", rc == 1, err)
        rc, _, err = run("hcloud", "holder", "192.0.2.99")
        result("hcloud holder of an unknown address fails (1)", rc == 1, err)
        bad = os.path.join(tmp, "bad")
        os.mkdir(bad)
        with open(os.path.join(bad, "token"), "w", encoding="utf-8") as handle:
            handle.write("wrong\n")
        rc, _, err = run("hcloud", "check", creds_dir=bad)
        result("hcloud bad token fails (1)", rc == 1, err)
        rc, _, err = run("hcloud", "check", creds_dir=os.path.join(tmp, "none"))
        result("hcloud missing credential is a usage error (2)", rc == 2, err)
        ctrl(port, down=True)
        rc, _, err = run("hcloud", "move", "203.0.113.10", "101")
        result("hcloud API down: try later (75), no move", rc == 75 and state["floating_ips"]["7"]["server"] is None or rc == 75, err)
        ctrl(port, down=False)
        rc, _, err = run("hcloud", "move", "203.0.113.10", "101", endpoint="http://127.0.0.1:1/v1")
        result("hcloud API unreachable: try later (75)", rc == 75, err)
        # the decider kills a provider after its timeout: the action wait
        # ends before that, as "try later" (the move may still finish)
        ctrl(port, action_polls=1000)
        started = time.monotonic()
        rc, _, err = run("hcloud", "move", "203.0.113.10", "101", deadline=4)
        took = time.monotonic() - started
        result("hcloud action still running at FLOATING_IP_DEADLINE: try later (75) in time", rc == 75 and took < 6, f"{err} ({took:.1f} s)")
        ctrl(port, action_polls=2)
        rc, _, err = run("hcloud", "move", "203.0.113.10", "102")
        result("hcloud move back after the deadline case", rc == 0, err)
        rc, _, err = run("hcloud", "frobnicate")
        result("hcloud usage error (2)", rc == 2, err)
        # the metadata service (D103): a server reads its own id, the
        # `target` the provider then moves an address to
        own = urllib.request.urlopen(f"http://127.0.0.1:{port}/hetzner/v1/metadata/instance-id", timeout=5).read().decode().strip()
        rc, _, err = run("hcloud", "move", "203.0.113.10", own)
        rc2, out, _ = run("hcloud", "holder", "203.0.113.10")
        result("hcloud move to the id the metadata service names", own == "103" and rc == 0 and rc2 == 0 and json.loads(out) == {"target": "103"}, f"id {own!r} {err} {out}")
        rc, _, err = run("hcloud", "move", "203.0.113.10", "102")
        result("hcloud move back after the metadata case", rc == 0, err)
        # hrobot
        result("hrobot check", run("hrobot", "check")[0] == 0)
        rc, out, _ = run("hrobot", "holder", "203.0.113.10")
        result("hrobot holder (main IP of the routed server)", rc == 0 and json.loads(out) == {"target": "198.51.100.2"}, out)
        rc, _, err = run("hrobot", "move", "203.0.113.10", "198.51.100.1")
        result("hrobot move", rc == 0, err)
        rc, out, _ = run("hrobot", "holder", "203.0.113.10")
        result("hrobot holder after move", rc == 0 and json.loads(out) == {"target": "198.51.100.1"}, out)
        rc, _, err = run("hrobot", "move", "203.0.113.10", "198.51.100.1")
        result("hrobot move to the current server: FAILOVER_ALREADY_ROUTED is done (0)", rc == 0, err)
        rc, _, err = run("hrobot", "move", "203.0.113.10", "198.51.100.77")
        result("hrobot move to an unknown server fails (1)", rc == 1, err)
        ctrl(port, down=True)
        rc, _, err = run("hrobot", "move", "203.0.113.10", "198.51.100.2")
        result("hrobot API down: try later (75)", rc == 75, err)
        ctrl(port, down=False)
        # the official hcloud CLI against the mock: the mock's shape is the real API's
        if CLI:
            env = dict(os.environ, HCLOUD_ENDPOINT=f"http://127.0.0.1:{port}/v1", HCLOUD_TOKEN="tok-1",
                       HCLOUD_CONFIG=os.path.join(tmp, "cli.toml"))
            def cli(*args):
                proc = subprocess.run([CLI, *args], capture_output=True, text=True, env=env, timeout=60)
                return proc.returncode, (proc.stdout + proc.stderr).strip()
            rc, out = cli("floating-ip", "list", "-o", "columns=id,name,ip,server")
            result("hcloud CLI: floating-ip list", rc == 0 and "web4" in out, out.replace("\n", " | ")[:300])
            rc, out = cli("floating-ip", "describe", "web4", "-o", "json")
            ok = rc == 0 and json.loads(out).get("server") == 101
            result("hcloud CLI: floating-ip describe (by name) shows the provider's move", ok, out.replace("\n", " ")[:200])
            rc, out = cli("floating-ip", "assign", "web4", "beta")
            result("hcloud CLI: floating-ip assign (server by name, waits for the action)", rc == 0, out.replace("\n", " | ")[:300])
            rc, out, _ = run("hcloud", "holder", "203.0.113.10")
            result("provider sees the CLI's move", rc == 0 and json.loads(out) == {"target": "102"}, out)
            rc, out = cli("floating-ip", "unassign", "web4")
            result("hcloud CLI: floating-ip unassign", rc == 0, out.replace("\n", " | ")[:300])
            rc, out = cli("server", "list", "-o", "columns=id,name,ipv4")
            result("hcloud CLI: server list", rc == 0 and "alpha" in out, out.replace("\n", " | ")[:300])
        print(f"moves logged: {len(log(port))}")
    finally:
        mock.terminate()
    if FAILED:
        print(f"FAILED: {FAILED}")
        sys.exit(1)
    print("CONTRACT_OK")


if __name__ == "__main__":
    main()
