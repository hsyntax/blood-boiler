#!/usr/bin/env bash
# Build a private worker image. Only the finished AMI ID goes to stdout.
set -euo pipefail
: "${AWS_REGION:?Set AWS_REGION to the worker region}"
export AWS_PAGER=""

ec2() { aws ec2 "$@" --output text; }
die() { echo "$*" >&2; exit 1; }

nonce=$(cat /proc/sys/kernel/random/uuid)
name="blood-boiler-ubuntu-26.10-amd64-$(date -u +%Y%m%dT%H%M%SZ)-${nonce:0:8}"
marker="BLOOD_BOILER_READY_$nonce"
failure="BLOOD_BOILER_FAILED_$nonce"
image=$(ec2 describe-images --no-paginate --owners 099720109477 --filters \
    'Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-stonking-26.10-amd64-server-*' \
    Name=architecture,Values=x86_64 Name=state,Values=available \
    --query 'sort_by(Images,&CreationDate)[-1].[ImageId,RootDeviceName]')
read -r base device <<< "$image"
[[ $base =~ ^ami-[0-9a-f]{17}$ && $device == /dev/* ]] || die "No Canonical Ubuntu 26.10 amd64 image in $AWS_REGION"

subnet_filter=(--filters 'Name=default-for-az,Values=true' 'Name=state,Values=available')
if [[ -n ${SUBNET_ID:-} ]]; then subnet_filter=(--subnet-ids "$SUBNET_ID"); fi
network=$(ec2 describe-subnets --no-paginate "${subnet_filter[@]}" --query 'sort_by(Subnets,&AvailabilityZone)[0].[SubnetId,VpcId]')
read -r subnet vpc <<< "$network"
id='([0-9a-f]{8}|[0-9a-f]{17})'
[[ $subnet =~ ^subnet-$id$ && $vpc =~ ^vpc-$id$ ]] || die "Set SUBNET_ID to a public subnet in $AWS_REGION"

group=
builder=
userdata=$(mktemp)
cleanup() {
    rm -f "$userdata"
    if [[ $builder =~ ^i-$id$ ]]; then
        ec2 terminate-instances --instance-ids "$builder" >/dev/null &&
            ec2 wait instance-terminated --instance-ids "$builder" ||
            echo "Check termination of $builder in $AWS_REGION" >&2
    fi
    if [[ $group =~ ^sg-$id$ ]]; then
        ec2 delete-security-group --group-id "$group" >/dev/null ||
            echo "Check deletion of $group in $AWS_REGION" >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Run after cloud-final so it cannot rewrite SSH keys or instance state
# after cleanup. /run is temporary and does not survive the snapshot.
cat > "$userdata" <<'USERDATA'
#!/bin/bash
set -euo pipefail
if [[ -z ${BLOOD_AMI_BUILD:-} ]]; then
    systemd-run --on-active=15min /usr/bin/systemctl --no-block poweroff
    install -m 0700 "$0" /run/blood-provision
    exec systemd-run --no-block --unit=blood-provision --property=After=cloud-final.service \
        --setenv=BLOOD_AMI_BUILD=1 /bin/bash /run/blood-provision
fi
exec > /dev/console 2>&1
USERDATA
{
    echo "trap 'echo; echo $failure' EXIT"
    cat "$(dirname "$0")/provision.sh"
    echo "trap - EXIT"
    echo "echo; echo '$marker'"
} >> "$userdata"
(( $(wc -c < "$userdata") <= 16384 )) || die "EC2 user data exceeds 16 KiB"
bash -n "$userdata"

# A new group has outbound access only. No key pair or instance profile.
echo "Building $name from $base in $AWS_REGION ($subnet)" >&2
group=$(ec2 create-security-group --group-name "$name" --description "Temporary AMI builder" \
    --vpc-id "$vpc" --query GroupId)
[[ $group =~ ^sg-$id$ ]] || die "Failed to create temporary security group $name"
builder=$(ec2 run-instances --image-id "$base" --instance-type t3.small --client-token "$nonce" \
    --subnet-id "$subnet" --security-group-ids "$group" --associate-public-ip-address \
    --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1 \
    --block-device-mappings "DeviceName=$device,Ebs={Encrypted=true,VolumeSize=20,VolumeType=gp3,DeleteOnTermination=true}" \
    --instance-initiated-shutdown-behavior stop --user-data "file://$userdata" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name}]" \
    --query 'Instances[0].InstanceId')
[[ $builder =~ ^i-$id$ ]] || die "Failed to launch temporary builder $name"
echo "Waiting for $builder to provision" >&2
ec2 wait instance-running --instance-ids "$builder"

# Stopped instances can return empty console output. Read the Nitro console
# while the builder is running, and only stop for imaging on explicit success.
for attempt in {1..60}; do
    console=$(ec2 get-console-output --latest --instance-id "$builder" --query Output)
    console=${console//$'\r'/}
    if grep -Fxq "$marker" <<< "$console"; then break; fi
    if grep -Fxq "$failure" <<< "$console" || (( attempt == 60 )); then
        tail -n 100 <<< "$console" >&2
        die "Provisioning failed or timed out on $builder"
    fi
    sleep 10
done
ec2 stop-instances --instance-ids "$builder" >/dev/null
ec2 wait instance-stopped --instance-ids "$builder"

tags="[{Key=Name,Value=$name},{Key=BloodBoilerImage,Value=ubuntu-26.10-v1},{Key=BaseAMI,Value=$base}]"
ami=$(ec2 create-image --instance-id "$builder" --name "$name" --query ImageId \
    --tag-specifications "ResourceType=image,Tags=$tags" "ResourceType=snapshot,Tags=$tags")
[[ $ami =~ ^ami-[0-9a-f]{17}$ ]] || die "Failed to create AMI $name"
echo "Waiting for $ami in $AWS_REGION" >&2
# A first encrypted snapshot can outlast the CLI's ten-minute waiter.
if ! ec2 wait image-available --image-ids "$ami"; then
    state=$(ec2 describe-images --image-ids "$ami" --query 'Images[0].State')
    case $state in
        available) ;;
        pending) ec2 wait image-available --image-ids "$ami" ;;
        *) die "Unexpected state for $ami: $state" ;;
    esac
fi
echo "$ami"
