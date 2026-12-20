"""Serve exactly one static page to the local WebKit test. Never expose files."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import subprocess
import threading
import os


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        page = b'<title>MyPaste Web Fixture</title><h1>Preview</h1>'
        self.send_response(200)
        self.send_header('Content-Type', 'text/html')
        self.send_header('Content-Length', str(len(page)))
        self.end_headers()
        self.wfile.write(page)

    def log_message(self, *args):
        pass


with HTTPServer(("127.0.0.1", 0), Fixture) as httpd:
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{httpd.server_port}/"
    result = subprocess.run(["target/checks/panel"], env=dict(os.environ, MYPASTE_LOCAL_TEST=url), timeout=90)
    httpd.shutdown()
    raise SystemExit(result.returncode)
