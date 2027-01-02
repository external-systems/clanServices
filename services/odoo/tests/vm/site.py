# What a person and a program do at an Odoo site, over HTTPS: run on the
# machine of the client, one JSON line on stdout.
#
#   site.py SOURCE SITE ACTION...
#
# login USER PASSWORD [TIMES]  the sign-in form; the statuses, and who is
#                              signed in at the end
# rpc USER PASSWORD DATABASE [TIMES]  /web/session/authenticate
# create NAME / find NAME      a contact, as the user of the last login
# socket                       the websocket: handshake, a ping, its answer
import http.client
import json
import os
import re
import socket
import ssl
import sys

source, site, action, *args = sys.argv[1:]
jar = f"/tmp/session-{site}"
extra = json.loads(os.environ.get("HEADERS", "{}"))


class Connection(http.client.HTTPSConnection):
    """From the address this client is to have."""

    def connect(self):
        plain = socket.create_connection((self.host, 443), timeout=60, source_address=(source, 0))
        self.sock = ssl.create_default_context().wrap_socket(plain, server_hostname=self.host)


def talk(sock):
    """Ping, what the pong brings back, and a close, as a browser does."""

    def frame(opcode, data):
        mask = os.urandom(4)
        return bytes([0x80 | opcode, 0x80 | len(data)]) + mask + bytes(byte ^ mask[n % 4] for n, byte in enumerate(data))

    sock.sendall(frame(0x9, b"still there"))
    got = b""
    while len(got) < 2 or len(got) < 2 + got[1]:
        part = sock.recv(200)
        if not part:
            return f"closed after {got!r}"
        got += part
    sock.sendall(frame(0x8, (1000).to_bytes(2, "big")))
    sock.recv(200)
    return got[2 : 2 + got[1]].decode() if got[0] == 0x8A else repr(got)


def ask(method, path, body=None, headers=None, session=""):
    connection = Connection(site, timeout=60)
    sent = {"Cookie": f"session_id={session}"} if session else {}
    connection.request(method, path, body, {**sent, **extra, **(headers or {})})
    answer = connection.getresponse()
    if answer.status == 101:
        return 101, talk(connection.sock), session
    text = answer.read().decode(errors="replace")
    cookie = re.search(r"session_id=([^;]+)", answer.headers.get("Set-Cookie") or "")
    return answer.status, text, cookie.group(1) if cookie else session


def call(path, params, session=""):
    body = json.dumps({"jsonrpc": "2.0", "method": "call", "params": params})
    status, text, session = ask("POST", path, body, {"Content-Type": "application/json"}, session)
    try:
        return json.loads(text), session
    except ValueError:
        return {"status": status, "text": text[:200]}, session


def saved():
    with open(jar) as file:
        return file.read()


def model(name, method, *arguments, **keywords):
    return call(f"/web/dataset/call_kw/{name}/{method}", {"model": name, "method": method, "args": arguments, "kwargs": keywords}, saved())[0]


result = None
try:
    if action == "login":
        user, password, times = args[0], args[1], int((args[2:] or ["1"])[0])
        statuses = []
        result = {"statuses": statuses}
        from urllib.parse import urlencode

        for number in range(times):
            _, page, session = ask("GET", "/web/login")
            token = re.search(r'name="csrf_token" value="([^"]+)"', page).group(1)
            form = urlencode({"csrf_token": token, "login": user, "password": password})
            status, page, session = ask("POST", "/web/login", form, {"Content-Type": "application/x-www-form-urlencoded"}, session)
            statuses.append(status)
        who, _ = call("/web/session/get_session_info", {}, session)
        result["user"] = (who.get("result") or {}).get("username")
        if result["user"]:
            with open(jar, "w") as file:
                file.write(session)
    elif action == "rpc":
        user, password, database, times = args[0], args[1], args[2], int((args[3:] or ["1"])[0])
        for number in range(times):
            answer, _ = call("/web/session/authenticate", {"db": database, "login": user, "password": password})
        result = {"uid": (answer.get("result") or {}).get("uid"), "error": str((answer.get("error") or {}).get("data", {}).get("message", ""))[:120]}
    elif action == "create":
        result = model("res.partner", "create", [{"name": args[0]}]).get("result")
    elif action == "find":
        result = model("res.partner", "search_count", [["name", "=", args[0]]]).get("result")
    elif action == "socket":
        status, text, _ = ask(
            "GET",
            "/websocket",
            None,
            {"Connection": "Upgrade", "Upgrade": "websocket", "Sec-WebSocket-Version": "13", "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "Origin": f"https://{site}"},
            saved(),
        )
        result = {"status": status, "pong": text[:200]}
except OSError as error:
    result = {"refused": str(error), **(result or {})}
print(json.dumps(result))
