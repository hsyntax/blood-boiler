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

The [gateway models](../gateway/src/enrollment_tests.blood) check challenge reuse, expiry and concurrent registrations. The [key model](src/account_model_tests.blood) explores competing changes to owners and agents using the production transaction conditions.

## Deploy a standalone gateway

Use a separate Terraform state and AWS environment. This creates a public EC2 gateway, Elastic IP, S3 artifact bucket, ECR repository, Lambda, DynamoDB table, KMS key, IAM roles and logs. The gateway and other resources incur charges. No build capacity is provisioned.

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

3. Create `hosted/infra/deployment.auto.tfvars` with `name`, `region`, `from_email`, `gateway_ami_id`, `gateway_vpc_id`, `gateway_subnet_id` and `gateway_host_secret_arn`. Use the ARN from step 2. Use AWS CLI, Terraform 1.10+ and Docker Buildx for these steps.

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
