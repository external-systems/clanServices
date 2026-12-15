"""A mock of the Hetzner Cloud floating IP API and the Robot failover API
 Shapes follow the official docs (providers.py).

    mock_api.py <port> <state.json>

state.json:
  {"token": "...", "robot_user": "...", "robot_password": "...",
   "servers": {"<id>": {"name": "...", "ip": "<main IPv4>", "route_via": "<underlay>"}},
   "floating_ips": {"<id>": {"name": "...", "ip": "203.0.113.10", "type": "ipv4", "server": null}},
   "route_hook": "ip route replace {ip} via {via}"}

A move runs `route_hook` (the provider's routing), so a VM suite sees
the address move. Control: POST /_control {"down": true|false, "slow": s,
"action_polls": n, "move_delay": s}. With `move_delay` a Cloud assign
switches that many seconds after the request, and its action runs until
then (a provider whose switch takes time). GET /_log lists every move
with its caller, the time it was asked for and the time it switched,
and how many switches are pending.

GET /hetzner/v1/metadata/instance-id is Hetzner Cloud's metadata
service: the id of the server that asks (the one whose `ip` is the
caller's address), as plain text, without a token.
"""

import base64
import socket
import ipaddress
import json
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
STATE = {}
ACTIONS = {}
LOG = []
CTRL = {"down": False, "slow": 0, "action_polls": 2, "move_delay": 0}
PENDING = {"n": 0}
COUNTER = {"action": 1000}


def location():
    return {"id": 1, "name": "fsn1", "description": "Falkenstein DC Park 1", "country": "DE", "city": "Falkenstein",
            "latitude": 50.47612, "longitude": 12.370071, "network_zone": "eu-central"}


def fip_json(fid, fip):
    return {"id": int(fid), "name": fip["name"], "description": None, "ip": fip["ip"], "type": fip["type"],
            "server": None if fip["server"] is None else int(fip["server"]), "dns_ptr": [],
            "home_location": location(), "blocked": False, "protection": {"delete": False}, "labels": {},
            "created": "2026-11-30T00:00:00+00:00"}


def server_json(sid, srv):
    return {"id": int(sid), "name": srv["name"], "status": "running", "created": "2026-11-30T00:00:00+00:00",
            "public_net": {"ipv4": {"ip": srv["ip"], "blocked": False, "dns_ptr": ""}, "ipv6": None, "floating_ips": [],
                           "firewalls": []},
            "private_net": [], "server_type": {"id": 1, "name": "cx22"}, "datacenter": {"id": 1, "name": "fsn1-dc14", "location": location()},
            "image": None, "iso": None, "rescue_enabled": False, "locked": False, "backup_window": None,
            "outgoing_traffic": 0, "ingoing_traffic": 0, "included_traffic": 0, "protection": {"delete": False, "rebuild": False},
            "labels": {}, "volumes": [], "load_balancers": [], "primary_disk_size": 40, "placement_group": None}


def route(ip, sid):
    via = STATE["servers"][str(sid)]["route_via"] if sid is not None else None
    hook = STATE.get("route_hook")
    if hook and via:
        net = ip if "/" in ip else (ip + ("/128" if ":" in ip else "/32"))
        subprocess.run(hook.format(ip=net, via=via), shell=True, check=False)


class Handler(BaseHTTPRequestHandler):
    server_version = "mock-hetzner/1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))

    def reply(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("RateLimit-Limit", "3600")
        self.send_header("RateLimit-Remaining", "3599")
        self.send_header("RateLimit-Reset", str(int(time.time()) + 1))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def hc_error(self, status, code, message):
        self.reply(status, {"error": {"code": code, "message": message, "details": {}}})

    def robot_error(self, status, code, message):
        self.reply(status, {"error": {"status": status, "code": code, "message": message}})

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    def gate(self):
        if CTRL["slow"]:
            time.sleep(CTRL["slow"])
        if CTRL["down"]:
            self.reply(503, {"error": {"code": "unavailable", "message": "mock is down"}})
            return False
        return True

    # --- dispatch ------------------------------------------------------------
    def do_GET(self):
        self.route("GET")

    def do_POST(self):
        self.route("POST")

    def route(self, method):
        url = urllib.parse.urlparse(self.path)
        path, query = url.path, urllib.parse.parse_qs(url.query)
        if path == "/_control" and method == "POST":
            CTRL.update(json.loads(self.body() or b"{}"))
            return self.reply(200, CTRL)
        if path == "/_log":
            return self.reply(200, {"moves": LOG, "ctrl": CTRL, "pending": PENDING["n"]})
        if path == "/hetzner/v1/metadata/instance-id" and method == "GET":
            return self.metadata()
        if path.startswith("/v1/"):
            return self.hcloud(method, path[3:], query)
        if path.startswith("/failover"):
            return self.robot(method, path)
        return self.hc_error(404, "not_found", "no such path")

    # --- Hetzner Cloud's metadata service ---------------------------------------
    def metadata(self):
        # the socket is dual-stack: an IPv4 caller is `::ffff:<address>`
        caller = self.client_address[0].removeprefix("::ffff:")
        sid = next((k for k, s in STATE["servers"].items() if s["ip"] == caller), None)
        if sid is None:
            return self.hc_error(404, "not_found", f"no server at {caller}")
        body = f"{sid}\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
        return None

    # --- Hetzner Cloud ---------------------------------------------------------
    def hcloud(self, method, path, query):
        if self.headers.get("Authorization") != f"Bearer {STATE['token']}":
            return self.hc_error(401, "unauthorized", "unable to authenticate")
        if not self.gate():
            return None
        parts = [p for p in path.split("/") if p]
        with LOCK:
            if parts == ["floating_ips"] and method == "GET":
                items = [fip_json(k, v) for k, v in sorted(STATE["floating_ips"].items())]
                if "name" in query:
                    items = [i for i in items if i["name"] == query["name"][0]]
                per = int(query.get("per_page", ["25"])[0])
                page = int(query.get("page", ["1"])[0])
                chunk = items[(page - 1) * per: page * per]
                last = max(1, (len(items) + per - 1) // per)
                return self.reply(200, {"floating_ips": chunk, "meta": {"pagination": {
                    "page": page, "per_page": per, "previous_page": page - 1 if page > 1 else None,
                    "next_page": page + 1 if page < last else None, "last_page": last, "total_entries": len(items)}}})
            if len(parts) == 2 and parts[0] == "floating_ips" and method == "GET" and parts[1].isdigit():
                fip = STATE["floating_ips"].get(parts[1])
                if fip is None:
                    return self.hc_error(404, "not_found", "Floating IP not found")
                return self.reply(200, {"floating_ip": fip_json(parts[1], fip)})
            if len(parts) == 4 and parts[0] == "floating_ips" and parts[2] == "actions" and method == "POST":
                fip = STATE["floating_ips"].get(parts[1])
                if fip is None:
                    return self.hc_error(404, "not_found", "Floating IP not found")
                req = json.loads(self.body() or b"{}")
                if parts[3] == "assign":
                    sid = req.get("server")
                    if str(sid) not in STATE["servers"]:
                        return self.hc_error(404, "not_found", "server not found")
                    if fip["server"] is not None and int(fip["server"]) == int(sid):
                        return self.hc_error(422, "floating_ip_assigned", "Floating IP is already assigned")
                elif parts[3] == "unassign":
                    fip["server"] = None
                    sid = None
                else:
                    return self.hc_error(404, "not_found", "no such action")
                COUNTER["action"] += 1
                aid = COUNTER["action"]
                delay = CTRL["move_delay"] if parts[3] == "assign" else 0
                ACTIONS[aid] = {"polls": CTRL["action_polls"] if not delay else 10 ** 9, "command": f"{parts[3]}_floating_ip",
                                "resources": [{"id": int(parts[1]), "type": "floating_ip"}] + ([{"id": int(sid), "type": "server"}] if sid else [])}
                entry = {"api": "hcloud", "ip": fip["ip"], "server": sid, "asked": round(time.time(), 2),
                         "caller": self.headers.get("User-Agent", "?")}
                if delay:
                    PENDING["n"] += 1
                    threading.Timer(delay, self.switch, (fip, sid, entry, aid)).start()
                else:
                    self.switch(fip, sid, entry, None, locked=True)
                return self.reply(201, {"action": self.action_json(aid, advance=False)})
            if len(parts) == 3 and parts[1] == "actions" and parts[0] == "floating_ips" and method == "GET":
                return self.get_action(parts[2])
            if parts == ["actions"] and method == "GET":
                # the official CLI waits with GET /actions?id=<id>&id=<id>
                ids = [int(i) for i in query.get("id", []) if i.isdigit() and int(i) in ACTIONS]
                acts = [self.action_json(i) for i in ids]
                return self.reply(200, {"actions": acts, "meta": {"pagination": {
                    "page": 1, "per_page": 25, "previous_page": None, "next_page": None, "last_page": 1, "total_entries": len(acts)}}})
            if len(parts) == 2 and parts[0] == "actions" and method == "GET":
                return self.get_action(parts[1])
            if parts == ["servers"] and method == "GET":
                items = [server_json(k, v) for k, v in sorted(STATE["servers"].items())]
                if "name" in query:
                    items = [i for i in items if i["name"] == query["name"][0]]
                return self.reply(200, {"servers": items, "meta": {"pagination": {
                    "page": 1, "per_page": 25, "previous_page": None, "next_page": None, "last_page": 1, "total_entries": len(items)}}})
            if len(parts) == 2 and parts[0] == "servers" and method == "GET":
                srv = STATE["servers"].get(parts[1])
                if srv is None:
                    return self.hc_error(404, "not_found", "server not found")
                return self.reply(200, {"server": server_json(parts[1], srv)})
        return self.hc_error(404, "not_found", f"no mock for {method} {path}")

    @staticmethod
    def switch(fip, sid, entry, aid, locked=False):
        """The provider's switch: the address points at `sid` and routes there."""
        def apply():
            fip["server"] = None if sid is None else int(sid)
            LOG.append(dict(entry, t=round(time.time(), 2)))
            route(fip["ip"], sid)
            if aid is not None:
                ACTIONS[aid]["polls"] = 0
                PENDING["n"] -= 1
        if locked:
            apply()
        else:
            with LOCK:
                apply()

    def action_json(self, aid, advance=True):
        act = ACTIONS[aid]
        if advance and act["polls"] > 0:
            act["polls"] -= 1
        done = act["polls"] <= 0
        return {"id": aid, "command": act["command"], "status": "success" if done else "running",
                "progress": 100 if done else 50, "started": "2026-11-30T00:00:00+00:00",
                "finished": "2026-11-30T00:00:01+00:00" if done else None, "resources": act["resources"], "error": None}

    def get_action(self, aid):
        if not aid.isdigit() or int(aid) not in ACTIONS:
            return self.hc_error(404, "not_found", "action not found")
        return self.reply(200, {"action": self.action_json(int(aid))})

    # --- Robot ------------------------------------------------------------------
    def robot(self, method, path):
        want = base64.b64encode(f"{STATE['robot_user']}:{STATE['robot_password']}".encode()).decode()
        if self.headers.get("Authorization") != f"Basic {want}":
            return self.robot_error(401, "UNAUTHORIZED", "Unauthorized")
        if not self.gate():
            return None
        ip = urllib.parse.unquote(path[len("/failover"):].strip("/"))
        with LOCK:
            if not ip and method == "GET":
                return self.reply(200, [{"failover": self.failover_json(f)} for f in STATE["floating_ips"].values()])
            fip = next((f for f in STATE["floating_ips"].values() if f["ip"].split("/")[0] == ip), None)
            if fip is None:
                return self.robot_error(404, "NOT_FOUND", "Failover IP address not found")
            if method == "GET":
                return self.reply(200, {"failover": self.failover_json(fip)})
            form = urllib.parse.parse_qs(self.body().decode())
            target = form.get("active_server_ip", [None])[0]
            sid = next((k for k, s in STATE["servers"].items() if s["ip"] == target), None)
            if target is None:
                return self.reply(400, {"error": {"status": 400, "code": "INVALID_INPUT", "message": "invalid input",
                                                  "missing": ["active_server_ip"], "invalid": None}})
            if sid is None:
                return self.robot_error(404, "FAILOVER_NEW_SERVER_NOT_FOUND", "Destination server not found")
            if fip["server"] is not None and str(fip["server"]) == sid:
                return self.robot_error(409, "FAILOVER_ALREADY_ROUTED", "The failover IP address is already routed to the selected server")
            fip["server"] = int(sid)
            LOG.append({"t": round(time.time(), 2), "api": "hrobot", "ip": fip["ip"], "server": int(sid),
                        "caller": self.headers.get("User-Agent", "?")})
            route(fip["ip"], sid)
            return self.reply(200, {"failover": self.failover_json(fip)})

    def failover_json(self, fip):
        first = STATE["servers"][sorted(STATE["servers"])[0]]
        active = None if fip["server"] is None else STATE["servers"][str(fip["server"])]["ip"]
        net = ipaddress.ip_network(fip["ip"] if "/" in fip["ip"] else fip["ip"] + ("/128" if ":" in fip["ip"] else "/32"), strict=False)
        return {"ip": str(net.network_address), "netmask": str(net.netmask), "server_ip": first["ip"],
                "server_ipv6_net": "2001:db8:ffff::", "server_number": 321, "active_server_ip": active}


def main():
    port, state_file = int(sys.argv[1]), sys.argv[2]
    with open(state_file, encoding="utf-8") as handle:
        STATE.update(json.load(handle))
    class Server(ThreadingHTTPServer):
        address_family = socket.AF_INET6

        def server_bind(self):
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
            super().server_bind()

    Server(("::", port), Handler).serve_forever()


if __name__ == "__main__":
    main()
