# Hosted Boiler SSH gateway

The gateway runs a single Blood command per SSH session. OpenSSH verifies possession of a plain Ed25519 key. A new key can start email verification before it has an account. Worker traffic goes directly from the client to its assigned worker.

## Sign up

Get the SSH gateway hostname and Ed25519 host fingerprint from the operator over a trusted channel. Compare the fingerprint at first login. Use a separate client key for each person or agent. Keep it outside all source trees.

```sh
ssh-keygen -t ed25519 -f "$HOME/.ssh/boiler"
ssh -o IdentitiesOnly=yes -i "$HOME/.ssh/boiler" boiler@boiler.example.com
```

Enter your email and the eight-digit code at the hidden prompts. Both inputs are hidden. The first key for an email address becomes an owner. Subsequent keys for the same verified email start as agents. If your SSH client offers multiple keys, the server can accept the first valid one for enrollment. Check which key is active before provisioning.

Using the same identity, configure the [client shims](../wrapper/README.md) and check your account.

```sh
export BOILER_GATEWAY=boiler.example.com
export BOILER_IDENTITY="$HOME/.ssh/boiler"
ssh -T -i "$BOILER_IDENTITY" -o IdentitiesOnly=yes "boiler@$BOILER_GATEWAY" whoami --json
```

An encrypted identity needs to be available through your local SSH agent for unattended builds. Every command accepts a final `--json` flag. Errors return a nonzero exit status. Commands run on the gateway have no shell, file transfer, forwarding or arbitrary execution.

| Command | Permission | Purpose |
| --- | --- | --- |
| `whoami` | New or enrolled key | Show enrollment or account status |
| `login start`, `login finish` | New key | Perform the email challenge over stdin |
| `provision` | Agent or owner | Acquire a worker or poll while it starts |
| `status`, `usage` | Agent or owner | Inspect worker state or usage |
| `stop` | Owner | Stop the assigned worker |
| `keys list` | Owner | List key identifiers and permissions |
| `keys approve <id>` | Owner | Promote another registered agent key to owner |
| `keys revoke <id>` | Owner | Block another key from the gateway |
| `tailnet status`, `tailnet connect`, `tailnet disconnect` | Owner | Manage private worker enrollment |

A key ID is the 64-character lowercase SHA-256 hex digest of the decoded SSH public key. Check the requesting device's key ID over a trusted channel before promoting it. Revocation blocks future gateway requests. An issued worker certificate or established worker connection can outlive revocation. Stop the worker if the key is compromised.

## Headless enrollment

Use the same key for both requests. Send exactly one JSON object on stdin with `ssh -T` and close the stream. Never put the OTP or a Tailscale auth key in SSH command arguments. Limit stdin to 2048 bytes.

| SSH command | JSON stdin | Success |
| --- | --- | --- |
| `login start --json` | `{"email":"you@example.com"}` | `{"state":"challenge","challenge":"…"}` |
| `login finish --json` | `{"challenge":"…","code":"01234567"}` | `state` is `ok`, with the account ID, key ID and role |
| `tailnet connect --json` | `{"secret":"…"}` | The account's network preference is updated |

The verification code is a string, valid for five minutes with up to five attempts. A Tailscale key enrolls workers in the customer's tailnet. It does not verify an email address or grant access to the gateway.

For interactive Tailscale entry request a PTY explicitly.

```sh
ssh -t -i "$BOILER_IDENTITY" -o IdentitiesOnly=yes "boiler@$BOILER_GATEWAY" tailnet connect
```

## Build and install

From the repository root on Linux x86-64 with Blood 0.0.23, libcurl and OpenSSL development headers, Python 3 and OpenSSH server installed, run the following as a regular user.

```sh
mkdir -p dist
(
    cd gateway
    blood pkg fetch &&
    blood test src/ &&
    blood check src/ &&
    blood lint src/ &&
    blood build --release gateway.main -o ../dist/gateway
)
./gateway/test-sshd.sh
```

The loopback test uses generated keys, binds an unprivileged SSH daemon to localhost, and passes the authorization helper's output to sshd as an authorized keys file. It exercises real SSH commands and hidden PTY prompts against a local fixture. Production uses [AuthorizedKeysCommand and ForceCommand](sshd_config) together. Never install the helper on an ordinary login account. It accepts new keys specifically because the dedicated daemon disallows general-purpose login.

The [Blood socket client](src/socket.blood) sends a single request per Unix socket connection, taking both addresses from OpenSSH. The [socket service](src/bridge.blood) runs `boiler-gateway invoke` as the dedicated `boiler-api` user. It uses the EC2 instance profile through IMDSv2 and calls only the configured unqualified API function through `blood-aws` with curl. It discards client trust claims. An optional local Tailscale policy can enable email-free signup for allowlisted peers. See the [operator guide](../hosted/README.md#network-modes) for setup.

The [gateway Terraform configuration](../hosted/infra/gateway.tf) installs the gateway binary on a dedicated Ubuntu 24.04 x86-64 instance. Supply an existing public subnet, VPC, trusted AMI and the ARN of a regional Secrets Manager secret encrypted with the AWS managed key. The secret must contain an unencrypted OpenSSH Ed25519 private host key as its SecretString. Keep that private key out of Terraform state and operator logs. Distribute only the public host key or its fingerprint to clients.

The [bootstrap](../hosted/infra/gateway.tftpl) replaces Ubuntu's SSH listener. The gateway accepts only the `boiler` account on port 22. It uses a socket-activated service for Lambda calls and denies instance metadata access to the session and key lookup users. Replacing the instance interrupts existing gateway sessions. The Elastic IP and host secret persist across replacements.

## What the models verify

The [enrollment models](src/enrollment_tests.blood) exercise two competing registrations. They cover two keys racing to create one account, two keys competing for the 64th key slot, and one key trying to join two accounts. Only the first registration for an email can grant ownership automatically. Later owner approval is a separate operation. A revoked key stays reserved, and an exhausted account cannot provision a new worker.

The challenge model checks the submitting key, challenge proof, five failed attempts, expiration at 300 seconds and single consumption. It assumes distinct proofs and uses the request timestamp even when an expired database row still exists. Each model also runs intentionally broken variants and requires a counterexample for each missing check.

The models use the gateway's command permissions and represent the [backend's conditional writes](../hosted/src/accounts.blood) as atomic transactions. They cover the admission decision at the quota boundary. They do not execute AWS services, test cryptographic primitives, or measure elapsed worker time.
