"""Exercise the wrapper's libcurl path with synthetic credentials and a local Lambda."""
import os
import subprocess
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread


class Invoke(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == "/2015-03-31/functions/local-test/invocations"
        assert self.headers["X-Amz-Invocation-Type"] == "RequestResponse"
        assert self.headers["X-Amz-Security-Token"] == "test-token"
        auth = self.headers["Authorization"]
        assert auth.startswith("AWS4-HMAC-SHA256 Credential=test/")
        assert "/us-west-2/lambda/aws4_request" in auth
        assert self.rfile.read(int(self.headers["Content-Length"])) == b'{"action":"acquire"}'
        self.server.calls += 1
        self.send_response(200)
        if self.server.fail:
            self.send_header("X-Amz-Function-Error", "Unhandled")
        self.end_headers()
        self.wfile.write(b'{"state":"ready","host":"loopback"}')


with HTTPServer(("127.0.0.1", 0), Invoke) as server:
    env = dict(os.environ, AWS_REGION="us-west-2", AWS_ACCESS_KEY_ID="test",
               AWS_SECRET_ACCESS_KEY="test-secret", AWS_SESSION_TOKEN="test-token",
               AWS_ENDPOINT_URL_LAMBDA=f"http://127.0.0.1:{server.server_port}",
               AWS_IGNORE_CONFIGURED_ENDPOINT_URLS="false", NO_PROXY="*", no_proxy="*",
               BLOOD_BOILER_TIMING="1")
    server.calls = 0
    Thread(target=server.serve_forever, daemon=True).start()
    for mode, fail in [("always", False), ("always", True), ("auto", True)]:
        server.fail = fail
        result = subprocess.run(["wrapper", "check"], env=dict(env, BOILER_REMOTE=mode),
                                stderr=subprocess.PIPE, text=True, timeout=90)
        print(result.stderr, end="")
        assert (result.returncode == 0) == (not fail or mode == "auto")
        assert ("Controller · " in result.stderr) == (not fail)
        assert ("Worker ready" in result.stderr) == (not fail)
        assert ("Local execution" in result.stderr) == (mode == "auto")
    server.shutdown()
    assert server.calls == 3
