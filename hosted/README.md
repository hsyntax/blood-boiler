# Standalone SSH gateway and authentication

Build and test SSH signup, email verification and key management without a worker, compiler archive, shim installation or cloud account. See the [SSH command guide](../gateway/README.md) for interactive and JSON login.

## Local build and test

Use Linux x86-64, Blood 0.0.23, Clang 16+, libcurl and OpenSSL development headers, OpenSSH client and server, Python 3 with boto3 and cryptography, and Docker or Podman. On Ubuntu 24.04 install `clang lld libcurl4-openssl-dev libssl-dev openssh-client openssh-server python3-boto3 python3-cryptography` in addition to your container runtime.

Run as a regular user from the repository root. Use the direct compiler to avoid starting an existing remote builder via an installed shim.

```sh
export BLOOD_REAL="$HOME/.blood/bin/blood"
./hosted/package.sh
(cd gateway && "$BLOOD_REAL" test --dev src/)
(cd hosted && "$BLOOD_REAL" test --dev src/)
./gateway/test-sshd.sh
./hosted/test.sh
```

The package script builds only `dist/gateway` and `dist/control`. The SSH test uses an unprivileged loopback daemon, disposable Ed25519 keys and a local socket fixture. The backend suite runs the compiled Lambda against a disposable DynamoDB Local database and loopback KMS and SES fixtures. No email is sent. Set `CONTAINER_RUNTIME=podman` for Podman or `DYNAMO_LOCAL=http://127.0.0.1:8000` for an existing local database. Tests create and delete randomly named tables. Set `PYTHON` to override `/usr/bin/python3`.

## How it works

OpenSSH proves possession of a key and runs the [Blood command handler](../gateway/src/main.blood). A separate socket service invokes the unqualified [authentication Lambda](src/main.blood) through the gateway instance role. Both use the curl backend of `blood-aws v0.3.0-beta.1`. The API role is limited to its logs, account table, verification key and email sender.

[Accounts](src/accounts.blood) stores SSH key fingerprints, mailbox bindings and KMS-backed OTP verifiers in DynamoDB. Challenges expire after five minutes or five attempts. Requests have per-address, mailbox and key limits. Successful verification consumes the challenge in the same transaction as registration. The first verified key becomes owner. Later keys are agents until promoted. Revocation leaves a tombstone. The 64-key limit includes revoked keys.

## Authentication models

The two Blood test commands above run ten bounded models. Each model must also find a counterexample when a guard is deliberately removed or a decision is made with stale data.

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

## Deploy a standalone gateway

Use a separate Terraform state and AWS environment. This creates a public EC2 gateway (`t3a.nano`), Elastic IP, S3 artifact bucket, ECR repository, Lambda, DynamoDB table, KMS key, IAM roles and logs. The gateway and other resources incur charges. No build capacity is provisioned.

The gateway's systemd socket allows up to 64 concurrent API requests. SSH sessions waiting for an email code do not occupy a socket connection.

1. Choose a verified regional SES sender, a trusted Ubuntu 24.04 amd64 AMI, a VPC and a public subnet with internet gateway access. Set `AWS_REGION` and `STATE_BUCKET` for an existing encrypted Terraform state bucket. Ensure SES permits sending to the test recipient.
2. Generate a dedicated, passphrase-free gateway host key on a trusted machine. Store the private key as a Secrets Manager SecretString. Preserve the fingerprint for client verification. Example commands follow.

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

3. Create `hosted/infra/deployment.auto.tfvars` with `name`, `region`, `from_email`, `gateway_ami_id`, `gateway_vpc_id`, `gateway_subnet_id` and `gateway_host_secret_arn`. Use the ARN from step 2. If the SES sending identity has a default configuration set, set `ses_configuration_set` to its name so the Lambda can send through it. Use AWS CLI, Terraform 1.10+ and Docker Buildx for these steps.

```sh
terraform -chdir=hosted/infra init -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="region=$AWS_REGION"
# First deployment only, before the image exists
terraform -chdir=hosted/infra apply -target=aws_ecr_repository.control

repo=$(terraform -chdir=hosted/infra output -raw control_repository_url)
tag=$(sha256sum dist/control | cut -d' ' -f1)
aws ecr get-login-password | docker login --username AWS --password-stdin "${repo%%/*}"
docker buildx build --platform linux/amd64 --provenance=false --sbom=false \
  -f hosted/Dockerfile --push -t "$repo:$tag" dist
export TF_VAR_control_image_digest=$(aws ecr describe-images --repository-name "${repo#*/}" \
  --image-ids imageTag="$tag" --query 'imageDetails[0].imageDigest' --output text)
terraform -chdir=hosted/infra plan -out=control.tfplan
terraform -chdir=hosted/infra apply control.tfplan
terraform -chdir=hosted/infra output -raw gateway_public_ip
```

4. Pin the gateway host fingerprint from step 2 and follow [signup](../gateway/README.md#sign-up). Verify that two keys for one mailbox receive the same account ID and different roles. Promote the second key, revoke it, and confirm it can no longer log in. The gateway exposes no administrative shell.

## Trusted tailnet

An optional operator-managed gateway already connected to a trusted tailnet can enable email-free signup. Put a root-owned `/etc/boiler-trusted-tailnet.json` on it with `{"tailnet":"STABLE_TAILNET_ID","users":["NUMERIC_USER_ID"]}`, allow the local API service to query Tailscale, and restart the gateway service to install its TUN ingress guard. This requires ordinary OpenSSH on the Tailscale interface, not Tailscale SSH. The gateway checks the destination, local tailnet ID, direct peer address and user ownership using the local daemon. Tagged devices, unlisted users and public sessions get no bypass. This creates a separate identity from email. The default public gateway has no tailnet membership.

The gateway reads the policy and daemon status before and after `tailscale whois`. Both snapshots must match the direct peer's node key, address and user. The check assumes authentic local daemon responses and cannot detect changes that reverse between reads. Removing a user from the policy prevents future email-free enrollment. Revoke previously registered SSH keys separately.
