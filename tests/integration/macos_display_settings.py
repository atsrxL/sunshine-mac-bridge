"""Exercise the built macOS configuration page against an isolated loopback fixture."""

import json
import os
import subprocess
import sys
import tempfile
import threading
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CHROME = os.getenv("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
ROOT = Path(sys.argv[1]).resolve()
SETTINGS = dict(enabled=True, disconnectPhysical=False, width=3040, height=1904,
                fps=60, hiDPI=True, clients=[dict(name="Tablet", width=1920, height=1080)])

# Drive the actual Vue controls. The only injected code lives in the fixture response.
DRIVER = b"""
<script>
const timer = setInterval(() => {
  const toggle = document.getElementById('macos_display_disconnect_physical');
  if (!toggle) return;
  clearInterval(timer);
  toggle.click();
  const rate = document.getElementById('macos_display_fps');
  rate.value = '120';
  rate.dispatchEvent(new Event('change'));
  document.getElementById('macos_display_hidpi').click();
  setTimeout(() => document.querySelector('button.btn-primary').click(), 100);
}, 100);
</script>
"""


class Fixture(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(ROOT), **kwargs)

    def log_message(self, *args):
        pass

    def respond(self, data, content_type="application/json"):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.end_headers()
        self.wfile.write(data if isinstance(data, bytes) else json.dumps(data).encode())

    def do_GET(self):
        if self.path == "/config":
            return self.respond((ROOT / "config.html").read_bytes() + DRIVER, "text/html; charset=utf-8")
        if self.path.startswith("/api/"):
            routes = {
                "/api/config": dict(platform="macos", macos_display_bridge=self.server.bridge),
                "/api/macos/display": SETTINGS,
                "/api/clients/list": dict(named_certs=[]),
                "/api/csrf-token": dict(token="fixture", csrf_token="fixture"),
            }
            return self.respond(routes.get(self.path, {}))
        return super().do_GET()

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.posts.append((self.path, data))
        self.respond(data)


def check(bridge):
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server, tempfile.TemporaryDirectory() as profile:
        server.bridge = bridge
        server.posts = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            page = subprocess.check_output([
                CHROME, "--headless", "--user-data-dir=" + profile, "--no-first-run",
                "--disable-background-networking", "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
                "--virtual-time-budget=5000", "--dump-dom",
                f"http://127.0.0.1:{server.server_port}/config#virtual-display",
            ], timeout=25, stderr=subprocess.PIPE)
        finally:
            server.shutdown()
        assert (b'id="macos_display_disconnect_physical"' in page) == bridge
        expected = dict(SETTINGS, disconnectPhysical=True, fps=120, hiDPI=False)
        assert server.posts == ([("/api/macos/display", expected)] if bridge else []), server.posts


if __name__ == "__main__":
    check(False)
    check(True)
    print("PASS: bridge visibility and saving display preferences without restarting Sunshine")
