"""Exercise the Blood secret journal against DynamoDB Local and loopback Secrets Manager."""
import json

import test_service as service


class SecretCleanup(service.LambdaFixture):
    def setUp(self):
        super().setUp()
        self.key = service.public()
        self.uid = self.login(self.key)["account"]
        self.vault = {}
        self.fail_delete = set()
        self.drop_create = self.drop_delete = self.race = False

    def user(self):
        return self.db.get_item(TableName=self.table, Key={"id": {"S": "user/" + self.uid}},
                                ConsistentRead=True)["Item"]

    def pending(self):
        rows = self.db.scan(TableName=self.table, ConsistentRead=True)["Items"]
        self.assertNotIn(service.TAILNET_KEY, json.dumps(rows))
        return [r for r in rows if "cleanup" in r]

    def sweep(self):
        # Advance only the journal deadlines. No worker stack exists yet.
        for row in self.pending():
            self.assertNotIn("expires", row)
            self.db.update_item(TableName=self.table, Key={"id": row["id"]}, UpdateExpression="SET #due = :now",
                                ExpressionAttributeNames={"#due": "due"}, ExpressionAttributeValues={":now": {"N": "1"}})
        return self.invoke({"action": "secrets"}, "sweep")

    def secrets_request(self, handler, target, data):
        if target == "secretsmanager.CreateSecret":
            name = data["Name"]
            self.assertTrue(name.startswith(f"boiler/tailnet/{self.uid}/"))
            self.assertIn("secret/" + name, [r["id"]["S"] for r in self.pending()])
            arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:" + name + "-AbCdEf"
            self.vault[arn] = name
            if self.drop_create:
                return  # Created, but the caller won't see the ARN.
            if self.race:
                # Cleanup wins the claim but stalls before deletion. A late
                # publication must still lose while the marker exists.
                self.fail_delete.add(arn)
                with self.assertRaises(service.Denied):
                    self.sweep()
            return handler.reply(dict(ARN=arn, Name=name, VersionId=data["ClientRequestToken"]))
        self.assertEqual(target, "secretsmanager.DeleteSecret")
        self.assertTrue(data["ForceDeleteWithoutRecovery"])
        key = data["SecretId"]
        arn = next((a for a, n in self.vault.items() if n == key), key)
        self.assertNotEqual(self.user().get("secret_id", {}).get("S"), arn)
        if arn in self.fail_delete:
            return handler.reply({"__type": "AccessDeniedException"}, 400)
        if not self.vault.pop(arn, None):
            return handler.reply({"__type": "ResourceNotFoundException"}, 400)
        if self.drop_delete:
            return
        return handler.reply({})

    def connect(self):
        self.call(self.key, "tailnet connect", secret=service.TAILNET_KEY)
        return self.user()["secret_id"]["S"]

    def test_rotation_and_disconnect_before_allocation(self):
        old = self.connect()
        self.fail_delete.add(old)
        active = self.connect()
        self.assertNotEqual(active, old)
        self.assertEqual(set(self.vault), {active, old})
        self.assertNotIn("project", self.user())
        self.assertEqual(len(self.pending()), 1)
        # A failed sweep is observable and the item stays available for retry.
        with self.assertRaises(service.Denied):
            self.sweep()
        self.fail_delete.clear()
        self.sweep()
        self.assertEqual(set(self.vault), {active})
        self.assertFalse(self.pending())
        self.drop_delete = True
        self.assertTrue(self.call(self.key, "tailnet disconnect")["cleanup_pending"])
        self.assertNotIn("secret_id", self.user())
        self.assertFalse(self.vault)
        self.assertEqual(len(self.pending()), 1)
        self.drop_delete = False
        self.sweep()
        self.assertFalse(self.pending())

    def test_uncertain_creation_uses_name_and_preserves_previous_key(self):
        old = self.connect()
        self.drop_create = True
        with self.assertRaises(service.Denied):
            self.connect()
        self.assertEqual(len(self.vault), 2)
        self.assertEqual(self.user()["secret_id"]["S"], old)
        self.invoke({"action": "secrets"}, "sweep")
        self.assertEqual(len(self.vault), 2)
        self.sweep()
        self.assertEqual(set(self.vault), {old})
        self.assertFalse(self.pending())

    def test_claim_fences_publication_after_failed_cleanup(self):
        old = self.connect()
        self.race = True
        with self.assertRaisesRegex(service.Denied, "State changed"):
            self.connect()
        self.assertEqual(self.pending()[0]["rev"]["N"], "2")
        self.fail_delete.clear()
        self.sweep()
        self.assertEqual(set(self.vault), {old})
        self.assertEqual(self.user()["secret_id"]["S"], old)
        self.assertFalse(self.pending())
