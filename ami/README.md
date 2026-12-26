# Private worker AMI

Build once per AWS account and region. Run [build.sh](build.sh) manually from a Linux checkout with Bash, AWS CLI v2 and an AWS identity that can manage EC2 instances, security groups, AMIs, snapshots and tags. The builder needs a public subnet with outbound internet access. Set `SUBNET_ID` if the default VPC is unavailable or unsuitable.

```sh
export AWS_REGION=us-west-2
aws sts get-caller-identity
time ./ami/build.sh
```

Progress goes to stderr. Save the AMI ID printed on stdout. EC2, the public IPv4 address and EBS storage incur charges. A successful build leaves a private AMI and an encrypted snapshot. Record elapsed time and inspect the snapshot after each build.

```sh
export TF_VAR_ami_id=ami-0123456789abcdef0  # Replace with the returned ID.
aws ec2 describe-images --owners self --image-ids "$TF_VAR_ami_id" \
  --query 'Images[].[Name,State,Public,BlockDeviceMappings[].Ebs.SnapshotId]'
aws ec2 describe-snapshots --owner-ids self \
  --filters Name=tag:BloodBoilerImage,Values=ubuntu-26.10-v1 \
  --query 'Snapshots[].[SnapshotId,StartTime,Encrypted,FullSnapshotSizeInBytes]' --output table
```

In the first successful `us-west-2` build on 2026-12-26, the script took 12 min 41 s including cleanup. The snapshot took 8 min 45 s and contained 8.38 GiB of written blocks. Incremental storage billing can differ from this value and from the 20 GiB root volume capacity.

## What runs

The script launches a temporary `t3.small` from Canonical's latest released Ubuntu 26.10 amd64 image with a new outbound-only security group, no key pair and no instance profile. After cloud-init finishes, [provisioning](provision.sh) updates packages, verifies downloads, installs service definitions and tests the compiler, linker, AWS CLI, Tailscale, rustup, sccache and archive tools. It then clears machine-specific state. The script waits for a unique success marker on the live instance console, stops the builder and creates the AMI.

The script attempts to terminate the builder and remove its security group even on failure. If interrupted, check EC2 for the printed instance ID and unique `blood-boiler-ubuntu-26.10-amd64-…` name. The guest shutdown timer stops the instance. A stopped builder still has billable storage. Check for an image and snapshot if creation was already underway.

Worker boot [mounts NVMe and installs the deployment](../infra/cloud-init.tftpl). The worker, cache helper and Blood bundle stay in S3. A Blood upgrade needs no image rebuild. APT timers are disabled to keep the runtime cache fingerprint stable. Rebuild for OS patches, updated tools or service changes. Plan to move to a supported release before [Ubuntu 26.10 support ends in July 2027](https://ubuntu.com/project/docs/release-team/list-of-releases/).

## Promote and roll back

1. For the initial deployment follow the [Terraform guide](../infra/README.md). For an update, record the current AMI ID and wait for the old worker to drain and terminate. Pause new builds during the change.
2. Set `ami_id` in the deployment's ignored variables file or use `TF_VAR_ami_id` above. A variables file takes precedence. Review `terraform plan` and apply from `infra/`. Confirm the launch template and controller's `RunInstances` policy both use the intended ID.
3. [Verify Blood and Cargo builds](../packaging/README.md#verify-a-deployment), including running downloaded executables on a client with compatible system libraries. Check for a fresh Tailscale node, the independent poweroff timer and the correct resource profile. Checkpoint, drain, then [verify restoration](../infra/README.md#operation-and-cleanup) on a second instance. Each new AMI has a separate snapshot prefix.
4. To roll back, repeat the drain, plan and apply with the last validated private AMI ID. Confirm a new worker uses it and completes a build. A stock Ubuntu AMI lacks the worker services.

Keep the active image and a tested rollback image. Review other candidates and superseded images across deployments before removing any. To delete one confirmed unused image and its associated snapshots, inspect the deletion results for skipped snapshots.

```sh
aws ec2 describe-images --owners self --filters Name=tag:BloodBoilerImage,Values=ubuntu-26.10-v1 \
  --query 'sort_by(Images,&CreationDate)[].[CreationDate,ImageId,Name]' --output table
aws ec2 deregister-image --image-id "${obsolete_ami_id:?Set the unused AMI ID}" --delete-associated-snapshots
```

## Measure cold starts

Measure the old deployment before switching over. Use the same region, instance type, deployment artifacts and comparable snapshot sizes. For each image, prime its own cache with the same workload, then measure at least three fresh instances. Wait for termination between runs.

- Record EC2 `LaunchTime` and the first heartbeat with a nonempty host in the controller's DynamoDB lease. Read it before the next heartbeat replaces the timestamp, within 30 seconds of readiness.
- Record the `cache restore: … compressed bytes in … ms` entry from the `blood-worker` journal and verify the restored digest before any checkpoint. Separate empty caches and failed restores from successful restores.
- For each instance subtract launch time from first heartbeat for total time, then subtract restore duration for time outside restore. Report medians of all three measurements per image. The client's ready message includes polling time.

## Offline tests

Run `./ami/test.sh` to exercise successful builds, slow snapshots, failed provisioning, missing success markers and timeouts with a mock AWS CLI. It never runs the guest script. Also run the [Terraform tests](../infra/README.md#offline-validation).
