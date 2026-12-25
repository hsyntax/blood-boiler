"""Gateway bridge and AWS adapter checks. No remote credentials or network required."""
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "api"))
from accounts import Denied
from service import AWS

verified_peer = runpy.run_path(str(Path(__file__).resolve().parents[1] / "boiler-api"))["verified_peer"]


class TrustedPeer(unittest.TestCase):
    def check(self, peer, dest="100.64.0.2", tailnet="ts-test", users=("42",)):
        config = dict(tailnet=tailnet, users=users)
        status = dict(BackendState="Running", CurrentTailnet=dict(StableID="ts-test"),
                      TailscaleIPs=["100.64.0.2"])
        with patch("subprocess.check_output", side_effect=[json.dumps(status), json.dumps(peer)]):
            return verified_peer("100.64.0.1", dest, config)

    def test_only_direct_user_owned_peer_in_configured_tailnet(self):
        peer = dict(UserProfile=dict(ID=42), Node=dict(User=42, Addresses=["100.64.0.1/32"]))
        self.assertEqual(self.check(peer), "ts-test/42")
        self.assertIsNone(self.check(peer, dest="10.0.0.2"))
        self.assertIsNone(self.check(peer, users=["123"]))
        self.assertIsNone(self.check(peer, tailnet="other"))
        self.assertIsNone(self.check(peer | dict(Node=dict(User=42, Addresses=["100.64.0.0/24"]))))
        peer["Node"]["Tags"] = ["tag:builder"]
        self.assertIsNone(self.check(peer))


class Adapter(unittest.TestCase):
    @patch("service.client")
    def test_host_proof_and_instance_match(self, client):
        aws = AWS()
        stack = dict(bucket="a", worker_role_id="AROA123", group="sg-a", template="lt-a", project="one")
        instance = "i-0123456789abcdef0"
        body = Mock()
        body.read.return_value = b"ssh-ed25519 ABCD root@ip-192-0-2-1"
        client.return_value.get_object.return_value = dict(Body=body)
        self.assertEqual(aws.proof(stack, instance), "ssh-ed25519 ABCD")
        client.return_value.get_object.assert_called_once_with(Bucket="a", Key=f"enroll/AROA123:{instance}/host")
        server = dict(State=dict(Name="running"), PublicIpAddress="54.10.1.2",
                      SecurityGroups=[dict(GroupId="sg-a")],
                      Tags=[dict(Key="aws:ec2launchtemplate:id", Value="lt-a"),
                            dict(Key="Project", Value="one"), dict(Key="Role", Value="worker")])
        client.return_value.describe_instances.return_value = dict(Reservations=[dict(Instances=[server])])
        self.assertEqual(aws.public_ip(stack, instance), "54.10.1.2")
        for field in ("group", "template", "project"):
            with self.assertRaises(Denied):
                aws.public_ip(stack | {field: "other"}, instance)
