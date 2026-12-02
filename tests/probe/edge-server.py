# round 5/6 probes: an HTTP and UDP server that answers its name and the
# client's address (probe-edge-hosts, k3s-data-plane round 6).
import http.server
import socket
import socketserver
import sys
import threading
import time

name, bind, tport, uport = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        if self.path.startswith("/drip"):
            self.send_response(200)
            self.send_header("Content-Length", "20")
            self.end_headers()
            for _ in range(20):
                self.wfile.write(b"x")
                self.wfile.flush()
                time.sleep(0.45)
            return
        if self.path.startswith("/bytes"):
            body = b"a" * 300000
        else:
            body = (name + " " + self.client_address[0] + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


    def do_POST(self):
        left = int(self.headers.get("Content-Length", "0"))
        got = 0
        while left > 0:
            chunk = self.rfile.read(min(left, 4096))
            if not chunk:
                break
            got += len(chunk)
            left -= len(chunk)
        body = (name + " " + self.client_address[0] + " " + str(got) + "\n").encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def udp():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((bind, uport))
    while True:
        d, peer = s.recvfrom(65535)
        s.sendto((name + " " + peer[0] + " " + str(len(d)) + "\n").encode(), peer)


threading.Thread(target=udp, daemon=True).start()
S((bind, tport), H).serve_forever()
