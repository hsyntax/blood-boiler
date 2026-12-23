# Builder infrastructure

Use one deployment per trusted team. Terraform owns the launch template. The controller owns the EC2 instances created from it. Applying Terraform creates persistent resources and starts the minute timer. The first client request starts billable compute.

## Prerequisites

- Use Terraform 1.7 or later and AWS CLI v2. Authenticate to the intended commercial AWS account, then check `aws sts get-caller-identity`. The operator needs deployment permissions for the resources in this directory, including ECR image push, Lambda image repository policy management and IAM role passing. Keep Terraform state private and use a locking backend for shared deployments.
- The default region is `us-east-1`. Check the regional EC2 Standard On-Demand vCPU quota for 32 vCPUs on `c8id.8xlarge` or 64 on `c8id.16xlarge`. Lambda needs quota to reserve one execution while leaving 100 unreserved. Terraform provisions a subnet per eligible standard availability zone. Set `availability_zone` to restrict launches to one zone and disable capacity fallback.
- An account administrator must enable [AWS outbound identity federation](https://tailscale.com/docs/features/workload-identity-federation) once under IAM account settings. Verify with `aws iam get-outbound-web-identity-federation-info`. Terraform reads this account-wide setting so destroying one stack leaves other workloads alone.
- Configure the [Tailscale Terraform provider](https://registry.terraform.io/providers/tailscale/tailscale/latest/docs) via its environment variables, for example `TAILSCALE_TAILNET` and `TAILSCALE_API_KEY`, using credentials that can manage federated identities for `tag:blood-builder`. These credentials stay on the deploying machine. The launch template only holds the public federation client ID and audience.
- Build the binaries and toolchain archive as described in the repository README. The input directory defaults to `../dist` and must contain `worker`, `cache` and `toolchain.tar.zst`. The archive must unpack directly to `bin/blood` and its runtime assets. Ensure the compiler and assets are readable by the unprivileged builder user.

## Tailnet policy

Merge the following example into the existing policy after replacing the example member. Review any broad grants already present. The rules are additive. Terraform leaves your shared tailnet policy untouched.

```json
{
  "groups": { "group:build-users": ["developer@example.com"] },
  "tagOwners": { "tag:blood-builder": ["autogroup:admin"] },
  "grants": [
    { "src": ["group:build-users"], "dst": ["tag:blood-builder"], "ip": ["tcp:22"] }
  ],
  "ssh": [
    { "action": "accept", "src": ["group:build-users"], "dst": ["tag:blood-builder"], "users": ["builder"] }
  ]
}
```

For clients with device tags, explicitly allow the corresponding tags in both source lists. The worker authenticates through an ephemeral preauthorized node scoped to the EC2 role and this one builder tag. Its security group accepts no inbound connections. It uses an automatic public address for outbound package downloads and Tailscale connectivity. The S3 gateway endpoint handles regional S3 traffic.

Builds and Tailscale SSH users share a Unix account, caches, and access to the instance profile via IMDSv2. Treat everyone with access as a trusted operator. The profile can write and delete cache objects, read the bootstrap artifacts, invoke the controller and request tokens for the scoped federation audience. The client policy grants invocation of the entire Lambda function, including its lifecycle actions. Only grant it to trusted principals. Do not run untrusted pull requests on this worker.

## Provision

From this directory, use a shell with Docker, a working buildx installation and the prebuilt Linux x86-64 `../controller/bootstrap`. Set the same region for Terraform and the CLI.

```sh
export AWS_REGION=us-east-1
export TF_VAR_region="$AWS_REGION"
terraform init
terraform fmt -check -recursive
terraform validate
terraform test

terraform apply -target=aws_ecr_repository.controller
repo=$(terraform output -raw controller_repository_url)
aws ecr get-login-password | docker login --username AWS --password-stdin "${repo%%/*}"
tag=$(date -u +%Y%m%d%H%M%S)
docker buildx build --platform linux/amd64 --provenance=false --sbom=false --push -t "$repo:$tag" ../controller
export TF_VAR_controller_image_digest=$(aws ecr describe-images \
  --repository-name "${repo#*/}" --image-ids "imageTag=$tag" \
  --query 'imageDetails[0].imageDigest' --output text)
terraform plan -out=builder.tfplan
terraform apply builder.tfplan
terraform output
```

Use the repository target only to bootstrap ECR. Preserve the digest for subsequent Terraform operations. The ECR repository uses immutable tags, so push each revision under a fresh tag. Deploy between builds and after the previous instance has terminated. This keeps in-progress bootstraps from referencing replaced artifacts. Keep the controller image available in ECR for as long as Lambda uses it.

Attach the policy identified by `terraform output -raw client_policy_arn` to your trusted client role. On each authorized client, configure `AWS_REGION`, the AWS credential provider and `BLOOD_CONTROLLER` from the `controller_name` output. The wrapper uses the Lambda Invoke API. There is no function URL or public SSH listener.

## Operation and cleanup

The controller starts in the first eligible zone. A definitive `InsufficientInstanceCapacity` response selects the next subnet on the next acquire. An ambiguous launch stays in its recorded subnet because [EC2 client tokens are zonal when you specify a subnet](https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-idempotency.html). Wait for pending launches and live workers to clear before replacing subnets. The original subnet uses `10.67.0.0/24`. Fallback subnets use a secondary `10.67.1.0/24` VPC range and share the same internet route, S3 gateway endpoint and worker security group.

On a quick restart, EC2 can still count the previous instance against the regional vCPU quota. For the first 90 seconds after a launch request, the controller treats `VcpuLimitExceeded` as pending. Each client poll retries with the original EC2 client token. Persistent quota errors appear in the Lambda logs and fail the acquisition.

The default idle interval is 600 seconds. The hard lifetime limit defaults to 21,600 seconds, including active jobs. Configure `idle_seconds` and `max_seconds` before deployment. If startup fails, inspect the Lambda log group and the EC2 console output. For a running instance an administrator can inspect the cloud-init output and the `blood-tailnet` and `blood-worker` systemd journals. Check that `/srv/blood` is a mount and that the worker's user manager exposes CPU and memory controllers.

As an independent backstop, cloud-init arms `blood-lifetime.timer` before formatting disks or installing packages. At `max_seconds + 120` seconds after boot it powers off the instance. The launch template makes guest shutdown terminate the instance. Verify with `systemctl list-timers blood-lifetime.timer`. This requires the guest to reach cloud-init and systemd to remain functional. An instance reboot starts a new guest timer. The scheduled controller separately checks for orphaned instances. Check the `<name>-controller-errors` CloudWatch alarm for Lambda errors including failed watchdog invocations. The alarm has no outbound notification action by default.

Use `ami_id` to pin a Canonical Ubuntu 24.04 amd64 image in the selected region. The default picks the latest matching AMI at deployment. Package repositories can still supply newer builds during startup. The S3 cache scope covers the AMI ID, toolchain archive, cache helper, installed package versions, and hashes of clang and ld.lld. Changes to these inputs start a fresh cache. This fingerprint is computed once during provisioning, so avoid in-place package upgrades on a running worker.

The worker only formats the one device identified as Amazon EC2 NVMe Instance Storage. It fails startup when that disk is missing or ambiguous. The disposable 20 GiB root volume is encrypted and deleted on termination. Avoid stopping and restarting workers because the instance store will be erased. Cache objects expire after 30 days by object age. Incomplete uploads expire after one day. The bucket's bootstrap artifacts and ECR images remain billable between builds. The log group retains seven days of logs.

Before destroying the stack, stop issuing builds, let the controller drain the worker and verify in EC2 that there are no live instances tagged `Project=<name>` and `Role=worker`. The Terraform state cannot terminate a worker launched by Lambda. Detach client policies first. The bucket and ECR repository deliberately refuse deletion while nonempty. When decommissioning, remove the disposable `cache/` prefix in the stack bucket and the stack's controller images after confirming no consumers remain. Terraform manages the bootstrap objects and removes them during destroy. Remove any dedicated tailnet policy entries separately.

## Offline validation

`terraform test` uses mocked providers. It exercises provisioning logic without access to AWS or Tailscale. If distribution artifacts have not been built, use temporary placeholder files exclusively for those mocks.

```sh
terraform init -backend=false
mkdir -p .terraform/test-dist
touch .terraform/test-dist/worker .terraform/test-dist/cache .terraform/test-dist/toolchain.tar.zst
terraform test -var=dist=.terraform/test-dist
```
