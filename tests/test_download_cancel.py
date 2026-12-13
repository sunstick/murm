"""Exercise real URLSession cancellation against a slow loopback-only server."""
import http.server
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest


class CancellationTest(unittest.TestCase):
    def test_waiters(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            exe = root / "test"
            runtime = Path(__file__).resolve().parents[1] / "macos/Sources/SottoApp/Runtime"
            subprocess.run(["swiftc", Path(__file__).with_name("download_cancel.swift"),
                            runtime / "SottoConfig.swift", runtime / "HFModelStore.swift",
                            "-o", exe], check=True)
            requests = []

            class SlowHandler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    name = Path(self.path).name
                    requests.append(name)
                    self.send_response(200)
                    self.send_header("Content-Length", str(4096 * 100))
                    self.end_headers()
                    try:
                        for _ in range(100):
                            self.wfile.write(bytes(4096))
                            (root / name).touch()
                            time.sleep(0.01)
                    except (BrokenPipeError, ConnectionResetError):
                        if name == "alone.gguf":
                            (root / "closed").touch()

            with http.server.ThreadingHTTPServer(("127.0.0.1", 0), SlowHandler) as server:
                threading.Thread(target=server.serve_forever, daemon=True).start()
                try:
                    subprocess.run([exe], check=True, timeout=15, env=dict(
                        os.environ, SOTTO_HOME=tmp, HF_HUB_CACHE=tmp, HF_TOKEN="", HUGGING_FACE_HUB_TOKEN="",
                        HF_ENDPOINT=f"http://127.0.0.1:{server.server_port}"))
                finally:
                    server.shutdown()
            self.assertEqual(requests, ["shared.gguf", "alone.gguf"])


if __name__ == "__main__":
    unittest.main()
