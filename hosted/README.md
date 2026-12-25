# Operate hosted Boiler

Hosted mode provides SSH signup and on-demand workers for unrelated accounts. This is a separate installation from the trusted, self-hosted builder. The public gateway accepts plain Ed25519 keys. A new key can only enroll until it proves access to the mailbox or comes from an explicitly trusted Tailscale identity.

- [Sign up and manage keys](../gateway/README.md)
- [Configure the Blood and Cargo shims](../wrapper/README.md#hosted-boiler)
- [Prepare isolated worker stacks](../infra/README.md#dedicated-hosted-stacks)

## Architecture and trust boundaries

OpenSSH verifies the client signature and runs a [Blood command handler](../gateway/src/main.blood). The gateway has no build shell or forwarding. A local socket service invokes the [account API](api/service.py) using the gateway's instance role. Python Lambda functions handle DynamoDB transactions, KMS code verification, SES, Secrets Manager, certificate signing and AWS APIs. The existing Blood Lambda controller handles each worker's lifecycle.

The pool consists of independent deployments. Each has one lease, one security group, a private bucket, an IAM role and a launch template. The first provision request permanently binds a free deployment to the account in a DynamoDB transaction. Simultaneous launches go through that account's serialized controller. Empty stacks have no build instance. A full pool returns an error. Adding capacity requires registering more stacks. Never recycle one between customers or put a self-hosted deployment in the pool.

The gateway passes the instance's address, a 15-minute user certificate and the host CA public key to the shim over authenticated SSH. The shim verifies a worker host certificate with the exact instance ID as principal. A single SSH connection carries the build, heartbeats and rsync, including builds longer than the certificate lifetime. Worker SSH accepts only the [shim commands and transfer paths](worker/command.py). A build can execute arbitrary code under the shared builder user within its own deployment. Give an agent access only if it can be trusted with this account's projects, caches, private network permissions and compute budget.

## Build and test

Use Linux x86-64. Follow the [packaging guide](../packaging/README.md#build-and-deploy) to build the worker, controller, cache, compiler archive and clients. The hosted additions need OpenSSH client and server, zip, Python 3.12, pip, boto3, cryptography with SSH certificate support, jq, rsync and Docker or Podman. From the repository root run

```sh
export BOILER_REMOTE=never BLOOD_REAL="$HOME/.blood/bin/blood"
./hosted/package.sh
(cd gateway && "$BLOOD_REAL" test --dev src/)
./gateway/test-sshd.sh
./wrapper/test-hosted.sh
./hosted/test.sh
```

The hosted package includes `dist/gateway` and `dist/hosted.zip`. The two SSH tests run as a regular user on loopback and mock the external service boundaries. The backend suite starts disposable DynamoDB Local and mocks email, credentials and compute. Set `PYTHON` if the test dependencies live outside the system Python. To reuse an existing local database set `DYNAMO_LOCAL=http://127.0.0.1:8000`. The tests create and delete randomly named tables.

## Deployment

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

4. Create `hosted/infra/deployment.auto.tfvars`. Set `name`, `region`, `from_email`, `gateway_ami_id`, `gateway_vpc_id`, `gateway_subnet_id` and `gateway_host_secret_arn`. Supply the union of **all** stack outputs in the following command. The registry contains no auth keys. Use an encrypted, versioned state bucket and a distinct state key per environment.

```sh
jq -es 'if length == 0 or (map(.project) | unique | length) != length
        then error("missing or duplicate tenant")
        else {tenants: map({key:.project, value:.}) | from_entries} end' \
  /secure/tenants/*.json > hosted/infra/tenants.auto.tfvars.json
terraform -chdir=hosted/infra init -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="region=$AWS_REGION"
terraform -chdir=hosted/infra plan -out=control.tfplan
terraform -chdir=hosted/infra apply control.tfplan
terraform -chdir=hosted/infra output -raw gateway_public_ip
```

5. Point the SSH hostname at the gateway address. Distribute its host fingerprint out of band. Test with two accounts and distinct keys before opening signups. Check each account gets a distinct controller, group, instance and cache, and cannot use the other's worker certificate. Verify cancellation, revocation, idle termination, clean relaunch, expiry of public rules and failed tailnet enrollment in staging. Monitor Lambda failures and SES sending limits. The gateway exposes only the service account, so replace a failed gateway through Terraform.

## Network modes

Public workers allow SSH from the observed IPv4 address of the authenticated gateway session. A rule lasts 16 minutes, with cleanup on a minute schedule and on subsequent requests. Up to 16 source addresses are admitted per account. Cloud security group changes and certificate expiry do not kill established connections. Revocation blocks new gateway operations. An existing credential can still open connections until it expires. For urgent containment, isolate and terminate the affected instance. The normal stop command drains work first.

For private workers, owners use `ssh -t boiler@HOST tailnet connect` with an ephemeral, reusable, tagged auth key. Use `tag:boiler`, pre-approve it when device approval is enabled, and limit tailnet policy to client-initiated TCP 22 to the tag. Review any existing broad grants that could let builds reach unrelated systems. Keep client and worker on the same tailnet. Change network settings while the worker is stopped. The control plane stores the auth key in Secrets Manager. The [root enrollment script](worker/enroll.py) gets it once, uses a temporary root-only file, verifies the tag and Tailscale IP, and binds OpenSSH to that IP. A failed enrollment never switches to public mode. Replace expired keys with the same command. Disconnect removes the stored credential. Revoke it in Tailscale as well.

Worker enrollment uses a tenant-specific Lambda alias and a write-once S3 object under the worker role session's [AWS user ID](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_variables.html). The API checks the host public key against that object, the current lease and the instance's EC2 tags and security group before issuing credentials. The SSH signing Lambda has a separate role. Its two Ed25519 CAs are created on first use and stored separately in Secrets Manager. Build users have no read permission on any of these secrets.

An optional operator-managed gateway already connected to a trusted tailnet can enable email-free signup. Put a root-owned `/etc/boiler-trusted-tailnet.json` on it with `{"tailnet":"STABLE_TAILNET_ID","users":["NUMERIC_USER_ID"]}`, allow the local API service to query Tailscale, and restart the gateway service to install its TUN ingress guard. This requires ordinary OpenSSH on the Tailscale interface, not Tailscale SSH. The gateway checks the destination, local tailnet ID, direct peer address and user ownership using the local daemon. Tagged devices, unlisted users and public sessions get no bypass. This creates a separate identity from email. The default public gateway has no tailnet membership. Customer worker auth keys never enroll the gateway. Public worker provisioning requires a gateway connection from the customer's public IPv4 address.

## Limits and metering

Each account has at most one active worker. Four build slots share 15 vCPUs on the default worker. The 10-minute idle and six-hour hard lifetime limits remain in effect. The service limits OTP requests per IP, email and key. A code is valid for five minutes and five attempts. Each verification is bound to its challenge and public key, with a KMS-backed verifier. Expiry is checked on redemption independently of database cleanup.

`quota_seconds` is a soft lifetime compute allowance per account, initially 36,000 seconds. Zero disables it. The scheduled task and provision requests initiate a graceful stop once the allowance is spent. Existing jobs may overrun the quota. `hourly_usd_micros` defaults to zero. Usage records preserve the rate for each measured interval. The `usage` command reports accumulated worker time and estimated charges. Sampling can miss the final interval before termination. No payment processor, invoice delivery or automatic charging is enabled. Set pricing and payment policy before offering paid service.
