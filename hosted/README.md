# Operate hosted Boiler

Hosted mode provides SSH signup and on-demand workers for unrelated accounts. This is a separate installation from the trusted, self-hosted builder. The public gateway accepts plain Ed25519 keys. A new key can only enroll until it proves access to the mailbox or comes from an explicitly trusted Tailscale identity.

- [Sign up and manage keys](../gateway/README.md)
- [Configure the Blood and Cargo shims](../wrapper/README.md#hosted-boiler)
- [Prepare isolated worker stacks](../infra/README.md#dedicated-hosted-stacks)

## Architecture and trust boundaries

OpenSSH verifies the client signature and runs a [Blood command handler](../gateway/src/main.blood). The gateway has no build shell or forwarding. A local socket service invokes the [Blood account API](src/main.blood) using the gateway's instance role. The API, scheduled sweeper and isolated [SSH signer](src/signer.blood) share one image. Only the signer Lambda runs the signing executable and has access to the CA keys. The gateway, control plane, worker and lifecycle controller pin [blood-aws v0.3.0-beta.1](https://github.com/hsyntax/blood-aws/tree/v0.3.0-beta.1) and use its curl transport. The [first-boot installer](infra/gateway.tftpl) uses Python to verify the gateway binary. The [socket client](../gateway/src/socket.blood), worker enrollment and forced command run in Blood.

The Lambda Runtime API supplies the invoked ARN. The API accepts account operations only on its unqualified name. Each worker has access to one enrollment alias. The controller similarly restricts worker calls to its report alias. The two independently synced Blood workspaces each include a copy of the small C Runtime API adapter. CI compares the copies.

The pool consists of independent deployments. Each has one lease, one security group, a private bucket, an IAM role and a launch template. The first provision request permanently binds a free deployment to the account in a DynamoDB transaction. Simultaneous launches go through that account's serialized controller. Empty stacks have no build instance. A full pool returns an error. Adding capacity requires registering more stacks. Never recycle one between customers or put a self-hosted deployment in the pool.

The gateway passes the instance's address, a 15-minute user certificate and the host CA public key to the shim over authenticated SSH. The shim verifies a worker host certificate with the exact instance ID as principal. A single SSH connection carries the build, heartbeats and rsync, including builds longer than the certificate lifetime. Worker SSH accepts only the [shim commands and transfer paths](../worker/src/ssh.blood). A build can execute arbitrary code under the shared builder user within its own deployment. Give an agent access only if it can be trusted with this account's projects, caches, private network permissions and compute budget.

## Build and test

Use Linux x86-64. Follow the [packaging guide](../packaging/README.md#build-and-deploy) to build the worker, controller, cache, compiler archive and clients. The hosted additions need libcurl and OpenSSL development headers, Docker Buildx, OpenSSH client and server, jq, rsync and Docker or Podman. The integration tests use Python 3, boto3 and cryptography with SSH certificate support. From the repository root run

```sh
./hosted/package.sh
(cd gateway && blood test --dev src/)
(cd hosted && blood test --dev src/)
./gateway/test-sshd.sh
./wrapper/test-hosted.sh
./hosted/test.sh
```

The hosted package includes three Blood executables, `dist/gateway`, `dist/control` and `dist/signer`. The [repository workspace](../workspace.blood) lets the hosted package import [blood-ssh](../blood-ssh/README.md) directly. The build uses `blood` on PATH by default. Set `BLOOD_REAL` to select a particular compiler. The two SSH tests run as a regular user on loopback and mock the external service boundaries. The backend suite runs the control and signer binaries through the Lambda Runtime API against disposable DynamoDB Local and loopback fixtures for the other AWS services. Set `PYTHON` if the test dependencies live outside the system Python. To reuse an existing local database set `DYNAMO_LOCAL=http://127.0.0.1:8000`. The tests create and delete randomly named tables.

## Verification

The [signer models](src/signer_model_tests.blood) explore two concurrent CA creators, signing endpoint and CA selection, and 60 request combinations covering role, instance ID, key and time bounds. Ten deliberately broken variants must produce counterexamples. The models assume atomic secret creation and authentic Lambda invocation metadata. The [integration tests](tests/test_service.py) exercise the signer with loopback Secrets Manager and verify the resulting certificates using OpenSSH and Python cryptography.

The [renewal model](src/renewal_model_tests.blood) follows a delivered certificate and one renewal across key revocation and worker replacement, including address reuse by another account. It runs the production connection checks with mock AWS responses and checks which instance and key reach the signer. A [signer test](tests/test_service.py) checks the principal and 15-minute lifetime on actual certificates. The model assumes that OpenSSH checks the exact instance principal and expiration on each new connection. It excludes established sessions.

The [account models](src/account_model_tests.blood) explore overlapping promotions and revocations. Key mutations check the caller, target, account revision and provisioning lock in the same transaction. A concurrent mutation may return a retryable conflict. Provisioning validates the key again while holding the lock. A crash can delay another operation until the 100-second lock expires. Both Lambda timeouts must stay below that lifetime.

The [access models](src/access_tests.blood) exercise single-use enrollment, recovery after delivery failure, network changes and certificate admission. The [secret cleanup model](src/secret_tests.blood) checks that cleanup cannot delete a published key and that retries eventually retire unused keys. The [ledger models](src/ledger_tests.blood) cover tenant claims, non-overlapping metering intervals, quota enforcement during firewall outages and lock recovery. Each includes deliberate faults that must produce counterexamples. These bounded tests exercise production decisions and selected transaction conditions. They assume atomic conditional writes, valid AWS and SSH identities, and eventual successful cleanup for progress. Integration tests cover the SDK and service boundaries.

### Authentication models

The gateway and hosted tests include ten bounded authentication models. Each model must also find a counterexample when a guard is deliberately removed or a decision is made with stale data.

| Model | What the test checks |
| --- | --- |
| [Challenge](../gateway/src/enrollment_tests.blood) | A code works only for its key and challenge, within the attempt and time limits. |
| [Concurrent signup](../gateway/src/enrollment_tests.blood) | Competing registrations preserve key uniqueness, the first owner and the 64-key limit. |
| [Command permissions](../gateway/src/protocol_tests.blood) | Agents need owner approval to manage keys. Revocation blocks later commands. |
| [Trusted peer](../gateway/src/tailnet_model_tests.blood) | Email-free signup requires matching policy and peer observations around the Tailscale lookup. |
| [OTP redemption](src/otp_model_tests.blood) | Two callers can reserve up to five attempts in total. A KMS timeout costs an attempt. Only the current reservation can commit, once. |
| [Signup retries](src/signup_model_tests.blood) | Two valid challenges compete for the same key or mailbox. Only committed registrations consume their challenges. After a lost reply, a fresh session recovers the committed role. |
| [Identity binding](src/lifecycle_model_tests.blood) | Email and tailnet signups cannot claim the same key, merge accounts on an ID collision or reuse a revoked key. |
| [Email limits](src/rate_model_tests.blood) | Two requests compete for the last slot of each fixed ten-minute quota, with failures and a window boundary between operations. |
| [Key changes](src/account_model_tests.blood) | Concurrent promotions and revocations preserve an owner and cannot restore a revoked key. |
| [Key listing](src/listing_model_tests.blood) | The caller must still own the account and the list must match one account revision when the API validates it. Retry if the account changed. |

The models assume atomic DynamoDB writes and consistent reads. Expiry and quotas use the request start time. Each quota is charged separately, so a later failure can leave earlier charges in place. The tests use the production transaction builders and policy checks alongside the DynamoDB Local integration suite.

The [gateway](../gateway/src/protocol_tests.blood) and [account API](src/permission_tests.blood) test every role against the same [command permissions](tests/permissions.json). The gateway checks command syntax and caller permissions. The API also checks the target key and its account. Denied commands may only read from DynamoDB.

[Input properties](../gateway/src/input_property_tests.blood) generate Ed25519 records, commands, key IDs and JSON documents, then check valid inputs and malformed variations. The [integration suite](tests/test_service.py) reads DynamoDB directly to confirm that successful registration deletes the OTP and that another pending challenge cannot rebind the key.

## Deployment

The gateway runs on a `t3a.nano`. Its systemd socket allows up to 64 concurrent API requests. SSH sessions waiting for an email code do not occupy a socket connection.

When upgrading the standalone gateway, reuse its Terraform state, stack name, host key and account table. Skip host key creation and ECR bootstrap if already configured. Existing accounts can keep signing in without a worker assignment. They default to public SSH for their first worker unless an owner selects a tailnet first. The first successful stack claim saves the network setting and assignment together.

1. Pick one AWS account and region, a unique control name such as `boiler-hosted`, a verified SES sender, an Ubuntu 24.04 amd64 AMI and a dedicated public subnet with internet gateway connectivity. Use SES production access for external recipients. Check quotas for VPCs, Lambda reserved concurrency, IAM roles and EC2 vCPUs. Each worker defaults to a 16-vCPU C8id. A public SSH gateway, Elastic IP, logs, secrets and other persistent resources cost money even while workers sleep.
2. In fresh deployment directories provision [one stack per available account](../infra/README.md#dedicated-hosted-stacks). Give each a unique name and its own Terraform state key. Use `hosted=true` and `enrollment_function="boiler-hosted-api"` for this example. Use the new controller image. Keep the self-hosted state and variable files separate. Save each stack's `terraform output -json tenant` to a separate file outside version control.
3. Generate a dedicated, passphrase-free gateway host key on a trusted machine. Store the private key as a Secrets Manager SecretString under a separate name outside the CA and tailnet prefixes. Preserve the fingerprint for client verification. Example commands follow.

```sh
(
  set -eu
  umask 077
  dir=$(mktemp -d)
  trap 'rm -rf -- "$dir"' EXIT
  ssh-keygen -q -t ed25519 -N '' -f "$dir/host"
  ssh-keygen -lf "$dir/host.pub"
  aws secretsmanager create-secret --name boiler-gateway-host \
    --secret-string "file://$dir/host" --query ARN --output text
)
```

4. Create `hosted/infra/deployment.auto.tfvars`. Set `name`, `region`, `from_email`, `gateway_ami_id`, `gateway_vpc_id`, `gateway_subnet_id` and `gateway_host_secret_arn`. If the SES sender has a default configuration set, set `ses_configuration_set` to its name. Supply the union of **all** stack outputs in the following command. The registry contains no auth keys. Use an encrypted, versioned state bucket and a distinct state key per environment.

```sh
jq -es 'if length == 0 or (map(.project) | unique | length) != length
        then error("missing or duplicate tenant")
        else {tenants: map({key:.project, value:.}) | from_entries} end' \
  /secure/tenants/*.json > hosted/infra/tenants.auto.tfvars.json
terraform -chdir=hosted/infra init -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="region=$AWS_REGION"
# First deployment only, before the image exists
terraform -chdir=hosted/infra apply -target=aws_ecr_repository.control

repo=$(terraform -chdir=hosted/infra output -raw control_repository_url)
tag=$(sha256sum dist/control dist/signer hosted/Dockerfile | sha256sum | cut -d' ' -f1)
aws ecr get-login-password | docker login --username AWS --password-stdin "${repo%%/*}"
docker buildx build --platform linux/amd64 --provenance=false --sbom=false \
  -f hosted/Dockerfile --push -t "$repo:$tag" dist
export TF_VAR_control_image_digest=$(aws ecr describe-images --repository-name "${repo#*/}" \
  --image-ids imageTag="$tag" --query 'imageDetails[0].imageDigest' --output text)
terraform -chdir=hosted/infra plan -out=control.tfplan
terraform -chdir=hosted/infra apply control.tfplan
terraform -chdir=hosted/infra output -raw gateway_public_ip
```

5. Point the SSH hostname at the gateway address. Distribute its host fingerprint out of band. Test with two accounts and distinct keys before opening signups. Check each account gets a distinct controller, group, instance and cache, and cannot use the other's worker certificate. Verify cancellation, revocation, idle termination, clean relaunch, expiry of public rules and failed tailnet enrollment in staging. Monitor Lambda failures and SES sending limits. The gateway exposes only the service account, so replace a failed gateway through Terraform.

For subsequent deployments use a fresh immutable image tag for each build or reuse the existing digest. When upgrading from an older Python deployment, switching a Lambda from ZIP to image packaging replaces that function. Remove any `lambda_zip` override. Schedule the change with workers stopped and review the plan for replacement of the signer and any older API or sweep functions. Keep the stack name and existing CA secrets unchanged so workers and clients retain their trust anchors.

## Staging validation

Use two dedicated staging accounts and verify each email through SSH first. Pin the gateway host key, ensure both workers are stopped, and make both owner identities available to OpenSSH. Configure one account for a test tailnet and leave the other public to exercise both paths. Run the following only against a staging installation. It starts two billable workers, consumes quota and binds two stacks permanently.

```sh
./hosted/staging.sh --provision staging.example.org ~/.ssh/boiler-a ~/.ssh/boiler-b
```

The probe requires distinct owners, builds and runs a small program on the client using each remote worker, compares instance IDs and checks usage. It requests graceful shutdown on exit. Confirm both instances terminate and check firewall cleanup. This is separate from CI and requires the packaged Blood shim at `dist/blood`.

## Network modes

Public workers allow SSH from the observed IPv4 address of the authenticated gateway session. A rule lasts 16 minutes, with cleanup on a minute schedule and on subsequent requests. Up to 16 source addresses are admitted per account. Cloud security group changes and certificate expiry do not kill established connections. Revocation blocks new gateway operations. An existing credential can still open connections until it expires. For urgent containment, isolate and terminate the affected instance. The normal stop command drains work first.

For private workers, owners use `ssh -t boiler@HOST tailnet connect` with an ephemeral, reusable, tagged auth key. Use `tag:boiler`, pre-approve it when device approval is enabled, and limit tailnet policy to client-initiated TCP 22 to the tag. Review any existing broad grants that could let builds reach unrelated systems. Keep client and worker on the same tailnet. Change network settings while the worker is stopped. The control plane stores the auth key in Secrets Manager. The [root enrollment command](../worker/src/enroll.blood) gets it once, uses a temporary root-only file, verifies the tag and Tailscale IP, and binds OpenSSH to that IP. A failed enrollment never switches to public mode. Replace expired keys with the same command. Disconnect removes the account’s reference to the credential. Revoke it in Tailscale as well.

The service records a unique secret name in DynamoDB before creating a key. Publishing the new key and queuing the old one for deletion happen in one transaction. Rotation and disconnect attempt immediate deletion. A separate scheduled task retries abandoned creations and failed deletions every minute, processing up to 16 entries per run after a two-minute delay. It also handles accounts with no assigned stack. Monitor sweep errors and the oldest pending entry in the `cleanup` index.

Worker enrollment uses a tenant-specific Lambda alias and a write-once S3 object under the worker role session's [AWS user ID](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_variables.html). The API checks the host public key against that object, the current lease and the instance's EC2 tags and security group before issuing credentials. The worker can consume the enrollment only once. A failed signer or secret read, or a worker report of a lost response, marks that instance for shutdown on the next poll or sweep. Provisioning can then start a new instance. If both the request and failure report are lost, the controller’s startup timeout still applies.

The SSH signing Lambda has a separate role. It reads unencrypted Ed25519 OpenSSH keys from `<name>/ca/user` and `<name>/ca/host` in Secrets Manager. It creates a key only on an explicit missing-secret response. If another invocation wins creation, it reloads the stored key. An uncertain creation result fails the request. Both certificates use the instance ID as their only principal and allow 60 seconds of backdating. User certificates expire after 15 minutes and host certificates after seven hours. Build users have no read permission on any of these secrets.

An optional operator-managed gateway already connected to a trusted tailnet can enable email-free signup. Put a root-owned `/etc/boiler-trusted-tailnet.json` on it with `{"tailnet":"STABLE_TAILNET_ID","users":["NUMERIC_USER_ID"]}`, allow the local API service to query Tailscale, and restart the gateway service to install its TUN ingress guard. This requires ordinary OpenSSH on the Tailscale interface, not Tailscale SSH. The gateway checks the destination, local tailnet ID, direct peer address and user ownership using the local daemon. Tagged devices, unlisted users and public sessions get no bypass. This creates a separate identity from email. The default public gateway has no tailnet membership. Customer worker auth keys never enroll the gateway. Public worker provisioning requires a gateway connection from the customer's public IPv4 address.

The gateway reads the policy and daemon status before and after `tailscale whois`. Both snapshots must match the direct peer's node key, address and user. The check assumes authentic local daemon responses and cannot detect changes that reverse between reads. Removing a user from the policy prevents future email-free enrollment. Revoke previously registered SSH keys separately.

## Limits and metering

Each account has at most one active worker. Four build slots share 15 vCPUs on the default worker. The 10-minute idle and six-hour hard lifetime limits remain in effect. The service limits OTP requests per IP, email and key. A code is valid for five minutes and five attempts. Each verification is bound to its challenge and public key, with a KMS-backed verifier. Expiry is checked on redemption independently of database cleanup.

`quota_seconds` is a soft lifetime compute allowance per account, initially 36,000 seconds. Zero disables it. The scheduled task and provision requests initiate a graceful stop once the allowance is spent. A stop is attempted even when ingress cleanup fails. Later sweeps retry closing grants for draining and terminated workers. Existing jobs may overrun the quota. `hourly_usd_micros` defaults to zero. Usage records preserve the rate for each measured interval. The `usage` command reports accumulated worker time and estimated charges. Sampling can miss the final interval before termination. No payment processor, invoice delivery or automatic charging is enabled. Set pricing and payment policy before offering paid service.
