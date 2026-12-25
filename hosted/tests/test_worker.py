"""Worker-side SSH allowlist and first-boot enrollment. No cloud or root required."""
import io
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

from hosted.worker import enroll
from hosted.worker.command import command


INSTANCE = "i-0123456789abcdef0"
KEY = "tskey-auth-fixture-key-123"
WORKER = "/usr/local/bin/blood-worker"
WORK = "ab" * 32
JOB = "cd" * 16
PAIR = f"{WORK} {JOB}"
WS = f"/srv/blood/workspaces/{WORK}"
JOB_DIR = f"/srv/blood/jobs/{JOB}"


class ForcedCommand(unittest.TestCase):
    def test_operations_and_matching_seed(self):
        for action in (f"reserve {PAIR}", f"reserve {PAIR} cargo", f"renew {PAIR}",
                       f"run {PAIR}", f"release {PAIR}", f"cancel {PAIR}",
                       f"rust {PAIR} 1.95.0 clippy", f"rust {PAIR} nightly-2026-01-02"):
            with self.subTest(action=action):
                self.assertEqual(command(f"{WORKER} {action}"), ([WORKER, *action.split()], {}))
        env = f"env BLOOD_REAL={WS}/seed BLOOD_STD_STORE=0 BLOOD_TOOLCHAIN_ACTIVE=1"
        self.assertEqual(command(f"{env} {WORKER} run {PAIR}"),
                         ([WORKER, "run", WORK, JOB], {
                             "BLOOD_REAL": f"{WS}/seed", "BLOOD_STD_STORE": "0", "BLOOD_TOOLCHAIN_ACTIVE": "1"}))
        for bad in (f"{env} {WORKER} run {'1' * 64} {JOB}", f"{env} {WORKER} reserve {PAIR}",
                    f"{WORKER} run {PAIR}; date", f"{WORKER} run {PAIR}\n",
                    f"{WORKER} rust {PAIR} --help", f"{WORKER} serve", "sh", "", "é", "x" * 1025):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                command(bad)

    def test_rsync_modes_and_paths_match_the_shims(self):
        # Captured with the actual Blood, Cargo and compiler seed rsync flags.
        cases = [
            ("-ltprce.iLsfxCIvu --delete-excluded --safe-links", f"{WS}/src/"),
            ("-lprce.iLsfxCIvu --delete-excluded --safe-links", f"{WS}/src/"),
            ("-tpce.LsfxCIvu", f"{WS}/seed"),
            ("-e.LsfxCIvu", f"{JOB_DIR}/request.json"),
            ("--sender -tpIe.LsfxCIvu", f"{JOB_DIR}/out/artifact"),
            ("--sender -tpe.LsfxCIvu", f"{WS}/target/debug/hello-world"),
        ]
        for flags, path in cases:
            request = f"rsync --server {flags} . {path}"
            with self.subTest(request=request):
                self.assertEqual(command(request), (["/usr/bin/rsync", *request.split()[1:]], {}))
                for bad in (request + "/..", request.replace(flags, flags + " --delete"),
                            request.replace(path, "/etc/boiler/host"), request.replace(path, path + " extra")):
                    with self.assertRaises(ValueError):
                        command(bad)
        for bad in (f"-e.LsfxCIvu . {WS}/seed", f"--sender -tpe.LsfxCIvu . {WS}/target/../keys",
                    f"--sender -tpIe.LsfxCIvu . {JOB_DIR}/request.json"):
            with self.assertRaises(ValueError):
                command(f"rsync --server {bad}")


class Tailnet(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        temp = self.enterContext(patch.object(enroll, "tempfile"))
        temp.NamedTemporaryFile.side_effect = lambda *, dir, mode: tempfile.NamedTemporaryFile(
            dir=directory.name, mode=mode)
        self.calls = self.enterContext(patch.object(enroll, "run", side_effect=self.invoke))
        self.status = {"BackendState": "Running", "Self": {"Tags": ["tag:boiler"]}}
        self.host = "100.64.1.2"
        self.fail_up = False

    def invoke(self, *argv):
        self.assertNotIn(KEY, " ".join(argv))
        if argv[:2] == ("tailscale", "up"):
            self.assertIn("--ssh=false", argv)
            self.assertIn("--accept-dns=false", argv)
            self.assertIn("--accept-routes=false", argv)
            self.assertIn("--advertise-tags=tag:boiler", argv)
            path = next(a for a in argv if a.startswith("--auth-key=file:"))
            self.secret = Path(path.removeprefix("--auth-key=file:"))
            self.assertEqual(self.secret.stat().st_mode & 0o077, 0)
            self.assertEqual(self.secret.read_text(), KEY)
            if self.fail_up:
                raise subprocess.CalledProcessError(1, argv)
        elif argv == ("tailscale", "status", "--json"):
            return json.dumps(self.status)
        elif argv == ("tailscale", "ip", "-4"):
            return self.host
        return ""

    def test_transient_key_is_removed_even_when_up_fails(self):
        self.assertEqual(enroll.join(KEY, INSTANCE), self.host)
        self.assertFalse(self.secret.exists())
        self.fail_up = True
        with self.assertRaises(subprocess.CalledProcessError):
            enroll.join(KEY, INSTANCE)
        self.assertFalse(self.secret.exists())

    def test_fail_closed_on_bad_key_address_tag_or_daemon(self):
        for bad in ("", "tskey-api-not-an-auth-key", KEY + "\n"):
            with self.assertRaises(ValueError):
                enroll.join(bad, INSTANCE)
        self.calls.assert_not_called()
        for host, tag, state in (("54.2.3.4", "tag:boiler", "Running"),
                                 (self.host, "tag:other", "Running"),
                                 (self.host, "tag:boiler", "Stopped")):
            self.status = {"BackendState": state, "Self": {"Tags": [tag]}}
            self.host = host
            with self.assertRaises(ValueError):
                enroll.join(KEY, INSTANCE)
            self.calls.assert_called_with("tailscale", "logout")
            self.assertFalse(self.secret.exists())


class Enrollment(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = lambda name: Path(directory.name) / str(name).lstrip("/")
        self.ssh = self.path("/etc/boiler/sshd_config")
        self.ssh.parent.mkdir(parents=True)
        self.path("/etc/systemd/system").mkdir(parents=True)
        ident = self.path("/var/lib/cloud/data/instance-id")
        ident.parent.mkdir(parents=True)
        ident.write_text(INSTANCE)
        self.ssh.with_name("host.pub").write_text("ssh-ed25519 TEST comment\n")
        self.enterContext(patch.object(enroll, "Path", side_effect=self.path))
        self.enterContext(patch.object(enroll, "open", side_effect=lambda name, mode: self.path(name).open(mode), create=True))
        system = self.enterContext(patch.object(enroll, "os"))
        system.environ = dict(AWS_REGION="us-west-2", BLOOD_CACHE_BUCKET="cache", BLOOD_ENROLLMENT_FUNCTION="enroll")
        self.calls = self.enterContext(patch.object(enroll, "run"))
        self.join = self.enterContext(patch.object(enroll, "join", return_value="100.64.1.2"))
        self.aws = self.enterContext(patch.object(enroll.boto3, "client", return_value=Mock())).return_value
        self.aws.get_caller_identity.return_value = {"UserId": "role:" + INSTANCE}
        self.data = dict(state="ok", instance=INSTANCE, network="public", host="54.2.3.4",
                         user_ca="user-ca", certificate="worker-cert")
        self.aws.invoke.side_effect = lambda **kw: {"Payload": io.BytesIO(json.dumps(self.data).encode())}

    def test_public_enrollment_scopes_access_to_the_instance(self):
        enroll.main()
        self.assertEqual(json.loads(self.aws.invoke.call_args.kwargs["Payload"]),
                         {"instance": INSTANCE, "key": "ssh-ed25519 TEST"})
        self.assertEqual(self.ssh.with_name("principals").read_text().strip(), INSTANCE)
        config = self.ssh.read_text().splitlines()
        for required in ("AuthorizedKeysFile none", "AllowUsers builder", "AuthenticationMethods publickey",
                         "DisableForwarding yes", "PermitTTY no", "ForceCommand /usr/local/bin/boiler-command",
                         "TrustedUserCAKeys /etc/boiler/users.pub", "AuthorizedPrincipalsFile /etc/boiler/principals"):
            self.assertIn(required, config)
        self.join.assert_not_called()
        self.assertEqual(self.path("/etc/blood-worker.env").read_text(), "BLOOD_HOST=54.2.3.4\n")

    def test_tailnet_never_opens_a_public_listener(self):
        self.data.update(network="tailnet", secret=KEY)
        self.join.side_effect = ValueError("enrollment failed")
        with self.assertRaises(ValueError):
            enroll.main()
        self.assertFalse(self.ssh.exists())
        report = json.loads(self.aws.invoke.call_args.kwargs["Payload"])
        self.assertTrue(report["failed"])
        self.assertNotIn(KEY, str(report))
        self.join.side_effect = None
        enroll.main()
        self.join.assert_called_with(KEY, INSTANCE)
        self.assertIn("ListenAddress 100.64.1.2\n", self.ssh.read_text())
        self.assertNotIn("0.0.0.0", self.ssh.read_text())
        self.assertEqual(self.path("/etc/blood-worker.env").read_text(), "BLOOD_HOST=100.64.1.2\n")

    def test_wrong_instance_or_unknown_network_never_starts_ssh(self):
        for bad in (dict(network="other"), dict(state="error"), dict(instance="i-00000000000000000")):
            with self.subTest(bad=bad), patch.dict(self.data, bad):
                with self.assertRaises((RuntimeError, ValueError)):
                    enroll.main()
                self.assertFalse(self.ssh.exists())
        self.aws.invoke.reset_mock()
        self.aws.get_caller_identity.return_value = {"UserId": "role:i-00000000000000000"}
        with self.assertRaises(RuntimeError):
            enroll.main()
        self.aws.invoke.assert_not_called()
        self.assertFalse(self.ssh.exists())
