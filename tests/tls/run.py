"""Checks `https` against servers with good and bad certificates."""

import http.server
import os
import ssl
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "tests"))
from certificates import make_certificates  # noqa: E402

received = []


class Handler(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        received.append((self.headers["Authorization"], len(body)))
        self.send_response(200)
        self.end_headers()

    def log_message(self, *args):
        pass


def serve(name):
    """Starts a server, and returns its port."""
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    if name:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(f"{name}.pem", f"{name}.key")
        server.socket = context.wrap_socket(server.socket, server_side=True)
    # A client that turns the certificate down makes the server complain.
    server.handle_error = lambda *args: None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_port


def main():
    with tempfile.TemporaryDirectory() as folder:
        client = f"{folder}/client"
        subprocess.run(
            ["mojo", "build", "-I", ".", "tests/tls/client.mojo", "-o", client],
            cwd=ROOT,
            check=True,
        )
        os.chdir(folder)
        make_certificates(Path(folder))
        trusted = {**os.environ, "SSL_CERT_FILE": f"{folder}/ca.pem"}
        untrusted = {**os.environ, "SSL_CERT_FILE": "/dev/null"}
        good, other, expired = map(serve, ("good", "other", "expired"))
        plain = serve(None)
        failed = False
        for url, env, expected in (
            (f"https://localhost:{good}", trusted, "ok"),
            (f"https://127.0.0.1:{good}", trusted, "ok"),
            (f"https://localhost:{good}", untrusted, "local issuer"),
            (f"https://localhost:{other}", trusted, "hostname mismatch"),
            (f"https://127.0.0.1:{other}", trusted, "IP address mismatch"),
            (f"https://localhost:{expired}", trusted, "has expired"),
            (f"https://localhost:{plain}", trusted, "TLS failed"),
        ):
            before = len(received)
            output = subprocess.run(
                [client, url], env=env, capture_output=True, text=True
            ).stdout.strip()
            # Nothing, above all no password, may reach a server that failed.
            is_sent = len(received) > before
            is_good = expected in output and is_sent == (expected == "ok")
            if is_sent and received[-1][0] != "Basic dXNlcjpwYXNz":
                is_good = False
            failed |= not is_good
            print("pass" if is_good else "FAILED", f"{expected}: {output}")
        print("sent bytes:", [size for _, size in received])
        os.chdir(ROOT)
    sys.exit(failed)


if __name__ == "__main__":
    main()
