import http.server
import importlib.util
import os
import pathlib
import threading
import unittest

SOURCE = os.environ.get("RELAY_ADMISSION", str(pathlib.Path(__file__).parent.parent / "relay_admission.py"))
spec = importlib.util.spec_from_file_location("relay_admission", SOURCE)
program = importlib.util.module_from_spec(spec)
spec.loader.exec_module(program)


def serve(status, body=b""):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.send_response(status)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


class Admission(unittest.TestCase):
    def ask(self, status, body=b""):
        server = serve(status, body)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return program.ask(f"http://127.0.0.1:{server.server_port}/verify", b"{}")

    def test_headscales_word_passes(self):
        for body in (b'{"Allow":true}', b'{"Allow":false}'):
            self.assertEqual(self.ask(200, body), (200, body))

    def test_a_front_without_headscale_is_no_refusal(self):
        for status in (500, 502, 503, 504):
            self.assertEqual(self.ask(status), (200, b'{"Allow":true}'))

    def test_a_refused_question_is_no_yes(self):
        for status in (400, 401, 403, 404):
            self.assertEqual(self.ask(status), (status, b""))

    def test_nobody_answers(self):
        server = serve(200)
        port = server.server_port
        server.shutdown()
        server.server_close()
        self.assertEqual(program.ask(f"http://127.0.0.1:{port}/verify", b"{}"), (200, b'{"Allow":true}'))

    def test_through_the_listener(self):
        behind = serve(200, b'{"Allow":false}')
        front = http.server.ThreadingHTTPServer(("127.0.0.1", 0), program.handler(f"http://127.0.0.1:{behind.server_port}/verify"))
        threading.Thread(target=front.serve_forever, daemon=True).start()
        for server in (behind, front):
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
        self.assertEqual(program.ask(f"http://127.0.0.1:{front.server_port}/", b"{}"), (200, b'{"Allow":false}'))


if __name__ == "__main__":
    unittest.main()
