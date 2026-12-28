"""floating-ip providers (specs/floating-ip.md section 5).

One program per provider, same contract:

    <program> holder <address>          -> stdout {"target": "<id>"} or {"target": null}
    <program> move <address> <target>   -> exit 0 when the provider reports done
    <program> check                     -> exit 0 when credentials and API answer

Exit codes: 0 done, 1 failed, 2 usage, 75 try later (rate limit, locked,
API down). Credentials are files in $CREDENTIALS_DIRECTORY (hcloud:
`token`; hrobot: `user`, `password`). Never in arguments.

$FLOATING_IP_DEADLINE (seconds, default 60): the program gives up (exit
75) before then. The decider sets it below the time it kills the
program at, so a `move` that may still be running at the provider is
reported as "try later", never cut off silently.

Provider facts (verified 2026-11-30 against the official docs):
- Hetzner Cloud API (https://api.hetzner.cloud/v1, OpenAPI cloud.spec.json):
  GET /floating_ips (filter name, label_selector; meta.pagination),
  GET /floating_ips/{id} (field `server`: id or null; `ip`: an IPv4
  address or an IPv6 /64), POST /floating_ips/{id}/actions/assign
  {"server": id} -> 201 action, GET /floating_ips/actions/{id} until
  status success or error. 422 floating_ip_assigned. Bearer token.
  3600 requests per hour per project (RateLimit-* headers), 429 when out.
  A floating IP may be assigned to a server in any location.
- Hetzner Robot web service (https://robot-ws.your-server.de):
  GET /failover/{ip} (field `active_server_ip`), POST /failover/{ip}
  form active_server_ip=<main IP of the server, or its main IPv6 subnet
  address>. 409 FAILOVER_ALREADY_ROUTED, 409 FAILOVER_LOCKED, 404
  FAILOVER_NEW_SERVER_NOT_FOUND. Basic auth (web service user). GET
  100 requests per hour, POST 50 per hour; 403 RATE_LIMIT_EXCEEDED.
  The failover IP must be configured on every server it can move to.
"""

import base64
import ipaddress
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DONE, FAILED, USAGE, LATER = 0, 1, 2, 75
# When this program gives up (monotonic seconds), see the module text.
DEADLINE = time.monotonic() + float(os.environ.get("FLOATING_IP_DEADLINE") or 60)


def remaining(cap=None):
    """Seconds left before the deadline (at most `cap`); none left: give up."""
    left = DEADLINE - time.monotonic()
    if left <= 0:
        raise ProviderError(LATER, "deadline reached")
    return left if cap is None else min(cap, left)


class ProviderError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def credential(name):
    base = os.environ.get("CREDENTIALS_DIRECTORY", "")
    path = os.path.join(base, name)
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()
    except OSError as error:
        raise ProviderError(USAGE, f"credential {name!r} not readable: {error}") from error


def request(method, url, headers, body=None, cap=10):
    """One HTTP call, within `cap` seconds and the deadline."""
    timeout = remaining(cap)
    data = None
    if body is not None:
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            payload = json.loads(raw) if raw else {}
        except ValueError:
            payload = {"raw": raw[:200].decode(errors="replace")}
        return error.code, payload
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        raise ProviderError(LATER, f"{method} {url}: {error}") from error


def same_address(address, provider_ip):
    """An IPv4 address equals; an IPv6 address lies in the provider's /64."""
    try:
        if "/" in provider_ip:
            return ipaddress.ip_address(address) in ipaddress.ip_network(provider_ip, strict=False)
        return ipaddress.ip_address(address) == ipaddress.ip_address(provider_ip)
    except ValueError:
        return False


class Hcloud:
    def __init__(self, endpoint):
        self.endpoint = endpoint.rstrip("/")
        self.headers = {
            "Authorization": f"Bearer {credential('token')}",
            "Content-Type": "application/json",
            "User-Agent": f"floating-ip/{os.uname().nodename}",
        }

    def call(self, method, path, body=None):
        status, payload = request(method, self.endpoint + path, self.headers, body)
        if status == 429 or status >= 500:
            raise ProviderError(LATER, f"{method} {path}: {status} {payload}")
        return status, payload

    def find(self, address):
        page = 1
        while True:
            status, payload = self.call("GET", f"/floating_ips?page={page}&per_page=50")
            if status == 401:
                raise ProviderError(FAILED, "unauthorized")
            if status != 200:
                raise ProviderError(FAILED, f"list floating IPs: {status} {payload}")
            for fip in payload.get("floating_ips", []):
                if same_address(address, fip["ip"]):
                    return fip
            nxt = payload.get("meta", {}).get("pagination", {}).get("next_page")
            if not nxt:
                raise ProviderError(FAILED, f"no floating IP holds {address}")
            page = nxt

    def holder(self, address):
        server = self.find(address).get("server")
        return None if server is None else str(server)

    def move(self, address, target):
        fip = self.find(address)
        if fip.get("server") is not None and str(fip["server"]) == str(target):
            return
        # The addresses of an instance move at the same time, to one
        # server: the API may lock it for each in turn.
        patience = time.monotonic() + LOCKED_FOR
        while True:
            status, payload = self.call("POST", f"/floating_ips/{fip['id']}/actions/assign", {"server": int(target)})
            locked = status == 423 or payload.get("error", {}).get("code") in ("locked", "conflict")
            if not locked or time.monotonic() >= patience or remaining() <= 2:
                break
            time.sleep(0.3)
        if status == 422 and payload.get("error", {}).get("code") == "floating_ip_assigned":
            if self.holder(address) == str(target):
                return
            raise ProviderError(FAILED, f"assign refused: {payload}")
        if locked:
            raise ProviderError(LATER, f"assign: {status} {payload}")
        if status != 201:
            raise ProviderError(FAILED, f"assign: {status} {payload}")
        action = payload["action"]
        while action["status"] == "running":
            # the action may still finish at the provider: "try later"
            # (the decider reads the holder again before it moves)
            if remaining() <= 1:
                raise ProviderError(LATER, f"action {action['id']} still running at the deadline")
            # the entry's replies are lost from the move to this answer
            time.sleep(0.3)
            status, payload = self.call("GET", f"/floating_ips/actions/{action['id']}")
            if status != 200:
                raise ProviderError(LATER, f"action {action['id']}: {status} {payload}")
            action = payload["action"]
        if action["status"] != "success":
            raise ProviderError(FAILED, f"action {action['id']}: {action.get('error')}")

    def check(self):
        status, payload = self.call("GET", "/floating_ips?per_page=1")
        if status != 200:
            raise ProviderError(FAILED, f"check: {status} {payload}")


class Hrobot:
    def __init__(self, endpoint):
        self.endpoint = endpoint.rstrip("/")
        token = base64.b64encode(f"{credential('user')}:{credential('password')}".encode()).decode()
        self.headers = {"Authorization": f"Basic {token}", "User-Agent": f"floating-ip/{os.uname().nodename}"}

    def call(self, method, path, form=None):
        headers = dict(self.headers)
        body = None
        if form is not None:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
            body = urllib.parse.urlencode(form).encode()
        # a switch may take Robot 90 to 110 s (limit L11): a POST waits
        # up to the deadline, a read 10 s
        status, payload = request(method, self.endpoint + path, headers, body, cap=None if form is not None else 10)
        code = payload.get("error", {}).get("code") if isinstance(payload, dict) else None
        if status >= 500 or code in ("RATE_LIMIT_EXCEEDED", "FAILOVER_LOCKED"):
            raise ProviderError(LATER, f"{method} {path}: {status} {payload}")
        return status, payload, code

    @staticmethod
    def path(address):
        """Robot's path of a failover address, in its canonical spelling
        (the decider may name an IPv6 address in full form)."""
        try:
            address = str(ipaddress.ip_address(address))
        except ValueError:
            pass
        return f"/failover/{urllib.parse.quote(address, safe=':')}"

    def holder(self, address):
        status, payload, _ = self.call("GET", self.path(address))
        if status != 200:
            raise ProviderError(FAILED, f"failover {address}: {status} {payload}")
        return payload["failover"].get("active_server_ip")

    def move(self, address, target):
        status, payload, code = self.call("POST", self.path(address), {"active_server_ip": target})
        if status == 200 or code == "FAILOVER_ALREADY_ROUTED":
            return
        raise ProviderError(FAILED, f"switch {address} -> {target}: {status} {payload}")

    def check(self):
        status, payload, _ = self.call("GET", "/failover")
        if status not in (200, 404):
            raise ProviderError(FAILED, f"check: {status} {payload}")


# how long a move waits for a lock of another one (seconds)
LOCKED_FOR = 8

PROVIDERS = {
    "hcloud": (Hcloud, "https://api.hetzner.cloud/v1"),
    "hrobot": (Hrobot, "https://robot-ws.your-server.de"),
}


def main(name, argv):
    cls, default = PROVIDERS[name]
    endpoint = os.environ.get("FLOATING_IP_ENDPOINT", default)
    try:
        provider = cls(endpoint)
        if argv[:1] == ["holder"] and len(argv) == 2:
            print(json.dumps({"target": provider.holder(argv[1])}))
        elif argv[:1] == ["move"] and len(argv) == 3:
            provider.move(argv[1], argv[2])
        elif argv == ["check"]:
            provider.check()
        else:
            print(f"usage: floating-ip-{name} holder <address> | move <address> <target> | check", file=sys.stderr)
            return USAGE
    except ProviderError as error:
        print(f"floating-ip-{name}: {error}", file=sys.stderr)
        return error.code
    return DONE


if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in PROVIDERS:
        print("usage: providers.py hcloud|hrobot <command> ...", file=sys.stderr)
        sys.exit(USAGE)
    sys.exit(main(sys.argv[1], sys.argv[2:]))
