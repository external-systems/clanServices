"""Between derper and Headscale's `/verify`: relay_admission.py <port> <url>.

derper lets a client in when nobody answers at the URL, and refuses it on
an answer that is no 200. A web front whose Headscale is stopped answers
502 or 503, which is no word about the client either: derper gets a yes
then, as it would without the front (D296). Headscale's own answers pass
unchanged.
"""
import http.server
import sys
import urllib.error
import urllib.request

LARGEST = 64 * 1024
OPEN = b'{"Allow":true}'


def ask(url, body, timeout=4):
    """The status and the body derper gets."""
    request = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            return answer.status, answer.read(LARGEST)
    except urllib.error.HTTPError as error:
        if error.code >= 500:
            print(f"Headscale is away (HTTP {error.code}): the client is let in", file=sys.stderr, flush=True)
            return 200, OPEN
        return error.code, b""
    except OSError as error:
        print(f"Headscale is away ({error}): the client is let in", file=sys.stderr, flush=True)
        return 200, OPEN


def handler(url):
    class Handler(http.server.BaseHTTPRequestHandler):
        timeout = 10

        def do_POST(self):
            size = int(self.headers.get("Content-Length") or 0)
            if not 0 < size <= LARGEST:
                self.send_error(400)
                return
            status, body = ask(url, self.rfile.read(size))
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    return Handler


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), handler(sys.argv[2])).serve_forever()
