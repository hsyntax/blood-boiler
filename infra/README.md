# Builder infrastructure

Use one deployment per trusted team. Terraform provisions the launch template and starts the watchdog. The controller launches EC2 instances on demand, outside Terraform state.

## Prerequisites

- Use Terraform 1.10 or later, AWS CLI v2 and jq. Authenticate to the intended commercial AWS account, then check `aws sts get-caller-identity`. The operator needs deployment permissions for the resources in this directory, including ECR image push, Lambda image repository policy management and IAM role passing.
- The default region is `us-east-1`. Check the regional EC2 Standard On-Demand vCPU quota for 16 vCPUs on the default `c8id.4xlarge`, 32 on `c8id.8xlarge` or 64 on `c8id.16xlarge`. See [worker resource limits](../docs/worker.md#build-limits) before choosing an instance type. Lambda needs quota to reserve one execution while leaving 100 unreserved. Terraform provisions a subnet per eligible standard availability zone. Set `availability_zone` to restrict launches to one zone and disable capacity fallback.
- An account administrator must enable [AWS outbound identity federation](https://tailscale.com/docs/features/workload-identity-federation) once under IAM account settings. Verify with `aws iam get-outbound-web-identity-federation-info`. Terraform reads this account-wide setting so destroying one stack leaves other workloads alone.
- Configure the [Tailscale Terraform provider](https://registry.terraform.io/providers/tailscale/tailscale/latest/docs) via its environment variables, for example `TAILSCALE_TAILNET` and `TAILSCALE_API_KEY`, using credentials that can manage federated identities for `tag:blood-boiler`. These credentials stay on the deploying machine. The launch template only holds the public federation client ID and audience.
- [Build the binaries and toolchain archive](../packaging/README.md#build-and-deploy). The input directory defaults to `../dist` and must contain `worker`, `cache` and `toolchain.tar.zst`. The archive must unpack directly to `bin/blood` with its runtime assets, plus `curl/include/curl` and `curl/lib/libcurl.a`. Worker startup checks that both the headers and the linked library are 8.21.0. Ensure the compiler and assets are readable by the `builder` user.

## Tailnet policy

Merge the following example into the existing policy after replacing the example member. Review any broad grants already present. The rules are additive. Terraform leaves your shared tailnet policy untouched.

```json
{
  "groups": { "group:build-users": ["developer@example.com"] },
  "tagOwners": { "tag:blood-boiler": ["autogroup:admin"] },
  "grants": [
    { "src": ["group:build-users"], "dst": ["tag:blood-boiler"], "ip": ["tcp:22"] }
  ],
  "ssh": [
    { "action": "accept", "src": ["group:build-users"], "dst": ["tag:blood-boiler"], "users": ["builder"] }
  ]
}
```

For clients with device tags, explicitly allow the corresponding tags in both source lists. The worker authenticates through an ephemeral preauthorized node scoped to the EC2 role and this one builder tag. Its security group accepts no inbound connections. It uses an automatic public address for outbound package downloads and Tailscale connectivity. The S3 gateway endpoint handles regional S3 traffic.

Builds and Tailscale SSH users share a Unix account, caches, and access to the instance profile via IMDSv2. The `builder` account belongs to the [Docker group](https://docs.docker.com/engine/install/linux-postinstall/), which grants root-level control of the worker. Treat everyone with access as a trusted operator. The profile can list the dedicated builder bucket, write and delete cache objects, read the bootstrap artifacts, invoke the controller and request tokens for the scoped federation audience. Bucket listing allows [sccache to distinguish missing objects from authorization failures](https://github.com/mozilla/sccache/blob/v0.23.0/docs/S3.md#permissions). The Terraform state bucket is separate. The client policy grants invocation of the entire Lambda function, including its lifecycle actions. Only grant it to trusted principals. Do not run untrusted pull requests on this worker.

## Terraform state

From `infra/`, select the deployment region on each machine. These examples use `us-west-2`. Keep the same account, region, bucket and key for the lifetime of the deployment. Use a different key or bucket for each additional stack.

```sh
export AWS_REGION=us-west-2
export TF_VAR_region="$AWS_REGION"
account=$(aws sts get-caller-identity --query Account --output text)
statebucket="blood-boiler-tfstate-$account-$AWS_REGION"
```

### Create the bucket once

Skip this step when connecting to an existing deployment. Confirm the name is unused before creating the bucket and setting its policy. Use a dedicated bucket outside the stack so `terraform destroy` leaves the state history intact. The worker and build clients do not need access. Treat all versions of state as sensitive. Keep the bucket separate from the cache lifecycle rules.

```sh
(
  set -eu
  set -- --bucket "$statebucket" --object-ownership BucketOwnerEnforced
  if [ "$AWS_REGION" != us-east-1 ]; then
    set -- "$@" --create-bucket-configuration "LocationConstraint=$AWS_REGION"
  fi
  aws s3api create-bucket "$@"
  set -- --bucket "$statebucket" --expected-bucket-owner "$account"
  aws s3api put-public-access-block "$@" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-versioning "$@" --versioning-configuration Status=Enabled
  aws s3api put-bucket-encryption "$@" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
  aws s3api put-bucket-policy "$@" --policy "$(jq -n --arg arn "arn:aws:s3:::$statebucket" '
    {Version:"2012-10-17",Statement:[{Sid:"RequireTLS",Effect:"Deny",Principal:"*",
     Action:"s3:*",Resource:[$arn,($arn+"/*")],Condition:{Bool:{"aws:SecureTransport":"false"}}}]}')"
)
```

### Connect from any checkout

The [S3 backend](https://developer.hashicorp.com/terraform/language/backend/s3) uses native locking. Grant operators `s3:ListBucket` on the bucket, `s3:GetObject` and `s3:PutObject` on `blood-boiler/terraform.tfstate` and its `.tflock` sibling, plus `s3:DeleteObject` on the lock only. Supply AWS credentials through your usual profile or role.

**Migrating local state once** requires a private backup of the current state and an unused destination key. Pause other Terraform runs, add [`-migrate-state`](https://developer.hashicorp.com/terraform/cli/commands/init#backend-initialization) to the init command below in the checkout holding the local state, and confirm the copy. Compare the resources and outputs before retiring the local copy.

```sh
aws s3api head-bucket --bucket "$statebucket" --expected-bucket-owner "$account" &&
  terraform init -backend-config="bucket=$statebucket" -backend-config="region=$AWS_REGION"
```

Check `terraform state list` and `terraform output` before making changes. If an existing deployment appears empty, stop and verify the account, bucket, key and workspace. Leave local state files and `.terraform/` on the original machine.

### Recover deployment inputs on a new machine

Reading state needs only backend access. To plan or apply from a fresh checkout, configure provider credentials and restore your overrides. This script recovers the region, image digest and idle interval from state and downloads the deployed artifacts from S3 with read access to the builder bucket.

```bash
(
  set -euo pipefail
  umask 077
  test ! -e deployment.auto.tfvars && test ! -e deployment.auto.tfvars.json || exit 1
  mkdir ../dist
  state=$(mktemp)
  trap 'rm -f "$state"' EXIT
  terraform state pull > "$state"
  jq -e '.resources[] | select(.type=="aws_lambda_function" and .name=="controller")
    | .instances[0].attributes
    | {region, controller_image_digest: (.image_uri | split("@")[1]),
       idle_seconds: (.environment[0].variables.BLOOD_IDLE_SECONDS | tonumber)}' \
    "$state" > deployment.auto.tfvars.json
  jq -er '.resources[] | select(.type=="aws_s3_object" and .name=="artifact")
    | .instances[].attributes | [.bucket, .key, .source_hash] | @tsv' "$state" |
  while IFS=$'\t' read -r bucket key sum; do
    file=${key##*/}
    case "$file" in worker|cache|toolchain.tar.zst) ;; *) exit 1 ;; esac
    aws s3 cp "s3://$bucket/$key" "../dist/$file"
    echo "$sum  ../dist/$file" | sha256sum -c -
  done
  terraform validate
)
```

Review `terraform plan` before applying. Update the ignored variables file when deploying a new image, since it takes precedence over `TF_VAR_*` environment variables.

## Provision

After initializing the backend, use a shell with Docker, a working buildx installation and the prebuilt Linux x86-64 `../controller/bootstrap`. Keep the region exports from above.

```sh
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

After `InsufficientInstanceCapacity`, the controller tries the next eligible zone immediately. An ambiguous launch stays in its recorded subnet because [EC2 client tokens are zonal when you specify a subnet](https://docs.aws.amazon.com/ec2/latest/devguide/ec2-api-idempotency.html). Wait for pending launches and live workers to clear before replacing [subnets](network.tf).

[Regional EC2–S3 transfers are free](https://aws.amazon.com/s3/faqs/), even across zones. S3 requests and storage are still billed. Each region needs its own deployment, tailnet identity, lease and caches. There is no automatic cross-region failover.

On a quick restart, EC2 can still count the previous instance against the regional vCPU quota. For the first 90 seconds after a launch request, the controller treats `VcpuLimitExceeded` and a capacity rejection from every eligible zone as pending. The next client poll retries with the original EC2 client token. After a capacity shortage it starts again at the first zone. Persistent errors appear in the Lambda logs and fail the acquisition.

Set `idle_seconds` (default 300) and `max_seconds` (default 10,800) before deployment. The three-hour lifetime starts at the launch request. The first heartbeat after provisioning and any reboot starts the idle clock. Acquisitions and busy heartbeats reset it. Allow time for the next idle heartbeat, final upload and termination. The [hard lifetime limit](../docs/worker.md#shutdown-and-recovery) can interrupt active jobs.

To verify a restart, record the worker instance ID and wait for EC2 to report `terminated`. Read `current` from each populated [snapshot prefix](../docs/worker.md#s3-snapshots)'s `latest.json` in S3. Start another build and check the new instance ID. Before its first checkpoint, compare those digests with the corresponding `.restored-*` files in `/srv/boiler/worker/cache/`. A fallback restore records `previous`. A new environment can have a different object prefix. Successful checkpoints also update these files.

If startup fails, inspect the Lambda log group and the EC2 console output. For a running instance an administrator can inspect the cloud-init output and the `blood-tailnet` and `blood-worker` systemd journals. Check that `/srv/boiler` is a mount and that the worker's user manager exposes CPU and memory controllers. As `builder`, inspect `cat /srv/boiler/worker/use-systemd` for the slot count, shared CPU budget and memory limit per slot in MiB. During a build, `systemctl --user show boiler.slice -p CPUQuotaPerSecUSec` should report `15s` on the default worker.

To verify [Docker and Testcontainers](../docs/worker.md#docker-and-testcontainers), connect over Tailscale SSH as `builder` and run the following checks. Both mount points should show the instance-store disk. The last command pulls a small test image, runs it and removes the container.

```sh
findmnt --mountpoint /var/lib/docker
findmnt --mountpoint /var/lib/containerd
docker version
docker run --rm hello-world
```

Verify the independent shutdown timer with `systemctl list-timers blood-lifetime.timer`. Cloud-init arms it before provisioning. The first boot records a deadline of `max_seconds + 120` seconds from boot in `/var/lib/cloud/instance/blood-poweroff`. Each reboot re-arms the timer for the remaining time. If the controller fails and systemd remains functional, the guest powers off at that deadline and EC2 terminates the instance. Check the `<name>-controller-errors` CloudWatch alarm for Lambda errors, including failed watchdog invocations. The alarm sends no notifications by default.

Use `ami_id` to pin a Canonical Ubuntu 24.04 amd64 image. The default selects the latest matching AMI at deployment. Terraform rejects an AMI if its root device size is unknown or exceeds 8 GiB.

On first boot, cloud-init refreshes APT and installs the build tools and available upgrades in one transaction. APT can add dependencies but cannot remove installed packages. Cloud-init then computes the [snapshot cache key](../docs/worker.md#s3-snapshots). Even a pinned AMI can receive new packages. If Ubuntu creates `/run/reboot-required`, cloud-init reboots the instance once before joining the tailnet or accepting jobs. The NVMe data survives the reboot. The worker checks the shutdown timer and calculates its memory limit on the final boot.

Workers sharing a deployment bucket use the same [APT rollout ID](https://manpages.ubuntu.com/manpages/noble/man5/apt_preferences.5.html). Ubuntu can still pause a rollout, but replacing a worker alone won't change which phased updates it receives. Periodic APT updates are disabled on the worker so packages stay consistent with the cache key. New updates apply on the next worker launch.

To investigate a slow start, check `/var/log/apt/history.log` and `/var/log/cloud-init-output.log`.

Startup formats exactly one Amazon EC2 NVMe Instance Storage disk and fails if it is missing or ambiguous. The [worker storage layout](../docs/worker.md#concurrency-and-storage) keeps installed commands on the encrypted 8 GiB gp3 root volume and places caches, build data and installation downloads on NVMe. Stopping the worker erases NVMe, and termination also deletes the root volume. Cache objects expire after seven days. Bootstrap artifacts and ECR images remain billable between builds. Logs expire after seven days.

To check a new worker, connect as `builder` via Tailscale SSH and run `df -h / /opt/blood /srv/boiler/worker ~/.cache /var/cache /var/lib/apt/lists /tmp /var/tmp`. The first two paths should use the root filesystem. The rest should share the instance-store device. The temporary directories are specific to the Tailscale service's mount namespace.

The launch template applies to new workers only. Deploy the worker and cache helper together, then update the Blood and Cargo wrappers before resuming builds. All three components must agree on the worker directory.

Before destroying the stack, stop issuing builds, let the controller drain the worker and verify in EC2 that there are no live instances tagged `Project=<name>` and `Role=worker`. Terraform cannot terminate workers launched by Lambda. Detach client policies first. The bucket and ECR repository deliberately refuse deletion while nonempty. When decommissioning, remove the disposable `cache/` prefix in the stack bucket and the stack's controller images after confirming no consumers remain. Terraform manages the bootstrap objects and removes them during destroy. Remove any dedicated tailnet policy entries separately.

## Offline validation

`terraform test` uses mocked providers. It exercises provisioning logic without access to AWS or Tailscale. If distribution artifacts have not been built, use temporary placeholder files exclusively for those mocks.

```sh
terraform init -backend=false
mkdir -p .terraform/test-dist
touch .terraform/test-dist/worker .terraform/test-dist/cache .terraform/test-dist/toolchain.tar.zst
terraform test -var=dist=.terraform/test-dist
```
