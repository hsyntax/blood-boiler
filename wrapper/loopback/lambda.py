"""Exercise the wrapper's libcurl path with synthetic credentials and a local Lambda."""
import fcntl
import json
import os
import select
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from threading import Thread


reuse = b'{"action":"reuse"}'
acquire = b'{"action":"acquire"}'


class Invoke(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == "/2015-03-31/functions/local-test/invocations"
        assert self.headers["X-Amz-Invocation-Type"] == "RequestResponse"
        assert self.headers["X-Amz-Security-Token"] == "test-token"
        auth = self.headers["Authorization"]
        assert auth.startswith("AWS4-HMAC-SHA256 Credential=test/")
        assert "/us-west-2/lambda/aws4_request" in auth
        request = self.rfile.read(int(self.headers["Content-Length"]))
        assert request in (acquire, reuse)
        self.server.calls.append(request)
        self.send_response(200)
        if self.server.fail or (self.server.reject_launch and request == acquire):
            self.send_header("X-Amz-Function-Error", "Unhandled")
        self.end_headers()
        if self.server.cold and request == reuse:
            self.wfile.write(b'{"state":"unavailable","host":""}')
        else:
            self.wfile.write(b'{"state":"ready","host":"loopback"}')


with HTTPServer(("127.0.0.1", 0), Invoke) as server, tempfile.TemporaryDirectory() as home:
    env = dict(os.environ, HOME=home, AWS_REGION="us-west-2", AWS_ACCESS_KEY_ID="test",
               AWS_SECRET_ACCESS_KEY="test-secret", AWS_SESSION_TOKEN="test-token",
               AWS_ENDPOINT_URL_LAMBDA=f"http://127.0.0.1:{server.server_port}",
               AWS_IGNORE_CONFIGURED_ENDPOINT_URLS="false", NO_PROXY="*", no_proxy="*",
               BLOOD_BOILER_TIMING="1")
    server.reject_launch = False
    Thread(target=server.serve_forever, daemon=True).start()
    if sys.argv[1:] == ["go"]:
        env.pop("BLOOD_BOILER_HOST", None)
        env.update(BOILER_REMOTE="auto", BLOOD_CONTROLLER="local-test")
        server.fail = False
        server.cold = False
        # Local-first commands spill over without a reuse probe on one CPU.
        pinned = ["taskset", "-c", str(min(os.sched_getaffinity(0)))]
        for command, expected in [
            (pinned + ["go", "test", "-count=1", "."], [acquire]),
            (pinned + ["go", "test", "-count=1", "./..."], [acquire]),
            (pinned + ["go", "vet", "./..."], [acquire]),
            (["go", "test", "-race", "./..."], [reuse]),
            (["go", "build", "./..."], [reuse]),
        ]:
            server.calls = []
            subprocess.run(command, env=env, check=True, timeout=90)
            assert server.calls == expected, (command, server.calls)
        sys.exit(0)

    for mode, fail, cold, pin in [
        ("always", False, False, False),
        ("always", True, False, False),
        ("auto", True, False, False),
        ("auto", False, False, False),
        ("auto", False, True, False),
        ("auto", False, True, True),
    ]:
        server.calls = []
        server.fail = fail
        server.cold = cold
        # Force a shortage independent of how busy the CI runner happens to be.
        command = ["wrapper", "check"]
        if pin:
            command = ["taskset", "-c", str(min(os.sched_getaffinity(0))), *command]
        result = subprocess.run(command, env=dict(env, BOILER_REMOTE=mode),
                                stderr=subprocess.PIPE, text=True, timeout=90)
        print(result.stderr, end="")
        if mode == "always":
            assert server.calls == [acquire]
        elif pin:
            assert server.calls == [reuse, acquire]
        elif cold:
            assert server.calls in ([reuse], [reuse, acquire])
        else:
            assert server.calls == [reuse]
        local = mode == "auto" and (fail or (cold and server.calls == [reuse]))
        assert (result.returncode == 0) == (not fail or mode == "auto")
        assert ("Controller · " in result.stderr) == (not fail and not local)
        assert ("Worker ready" in result.stderr) == (not fail and not local)
        assert ("Local execution" in result.stderr) == local
    # A preflight fallback also publishes demand. Keep the compiler alive
    # after SIGKILL and check the actual kernel lock from another process.
    probe = Path(home) / "compiler"
    probe.write_text("#!/bin/sh\necho ready\nread -r release\n")
    probe.chmod(0o755)
    server.fail = True
    job = subprocess.Popen(["wrapper", "check"], env=dict(env, BOILER_REMOTE="auto",
                           BLOOD_REAL=str(probe), BLOOD_JOBS="4"),
                           stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        assert select.select([job.stdout], [], [], 15)[0]
        assert job.stdout.readline() == b"ready\n"
        directory = Path(home) / ".cache/blood-boiler/admission"
        claim, = directory.glob("job-*")
        # The idle compiler starts at four CPUs. Four low samples must
        # eventually release a core without dropping the inherited lock.
        usage = directory / f"usage-{claim.name}"
        until = time.monotonic() + 10
        while not usage.exists() or json.loads(usage.read_text())["cores"] > 3:
            assert time.monotonic() < until, "idle compiler reservation did not decay"
            time.sleep(0.05)
        job.kill()
        job.wait(timeout=5)
        with claim.open() as fd:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("compiler lost reservation when wrapper was killed")
            server.calls = []
            server.fail = False
            server.cold = True
            cpus = ",".join(map(str, sorted(os.sched_getaffinity(0))[:3]))
            subprocess.run(["taskset", "-c", cpus, "wrapper", "check"],
                           env=dict(env, BOILER_REMOTE="auto"), check=True, timeout=90)
            assert server.calls == [reuse, acquire]
            assert claim.exists()
            job.stdin.close()
            assert select.select([job.stdout], [], [], 10)[0] and not job.stdout.read()
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    finally:
        job.stdin.close()
        job.kill()
        job.wait(timeout=5)

    # A second client observes the shared cooldown even on a quiet host.
    server.calls = []
    until = directory / "memory-until"
    until.write_text(str(time.monotonic_ns() + 15_000_000_000))
    subprocess.run(["wrapper", "check"], env=dict(env, BOILER_REMOTE="auto"),
                   check=True, timeout=90)
    assert server.calls == [reuse, acquire]
    until.unlink()

    # Start four independent clients together, and hold every compiler until
    # all admission decisions are visible. Simulate a failed cold launch so
    # the same probe runs on fallback. Host load can only reduce admissions.
    server.calls = []
    server.reject_launch = True
    cpus = ",".join(map(str, sorted(os.sched_getaffinity(0))[:5]))
    jobs = []
    try:
        for _ in range(4):
            jobs.append(subprocess.Popen(["taskset", "-c", cpus, "wrapper", "check"],
                        env=dict(env, BOILER_REMOTE="auto", BLOOD_REAL=str(probe), BLOOD_JOBS="2"),
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for proc in jobs:
            assert select.select([proc.stdout], [], [], 15)[0]
            assert proc.stdout.readline() == b"ready\n"
        assert server.calls.count(reuse) == 4
        assert server.calls.count(acquire) >= 2
        assert len(list(directory.glob("job-*"))) == 4
        for proc in jobs:
            _, err = proc.communicate(b"finish\n", timeout=10)
            assert proc.returncode == 0 and b"reserved 2 CPU" in err, err
    finally:
        for proc in jobs:
            proc.stdin.close()
            proc.kill()
            proc.wait(timeout=5)
    server.shutdown()
