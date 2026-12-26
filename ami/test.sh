#!/usr/bin/env bash
# Exercise the builder without AWS credentials or executing guest user data.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" AWS_REGION=us-west-2 MOCK_DIR="$tmp"
unset SUBNET_ID
cat > "$tmp/aws" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ $1 == ec2 ]]
echo "$*" >> "$MOCK_DIR/calls"
case $2 in
    describe-images)
        if [[ $* == *--image-ids* ]]; then echo pending; exit 0; fi
        [[ $* == *'--owners 099720109477'* && $* == *ubuntu-stonking-26.10-amd64-server-* ]]
        echo "ami-11111111111111111 /dev/sda1" ;;
    describe-subnets) echo "subnet-0123456789abcdef0 vpc-0123456789abcdef0" ;;
    create-security-group) echo sg-0123456789abcdef0 ;;
    run-instances)
        [[ $* == *Encrypted=true* && $* == *HttpTokens=required* && $* != *--iam-instance-profile* && $* != *--key-name* ]]
        while [[ $1 != --user-data ]]; do shift; done
        cp "${2#file://}" "$MOCK_DIR/userdata"
        echo i-0123456789abcdef0 ;;
    get-console-output)
        [[ $* == *--latest* ]]
        case $SCENARIO in
            missing) echo BLOOD_BOILER_READY_stale ;;
            failed) grep -oE 'BLOOD_BOILER_FAILED_[a-f0-9-]+' "$MOCK_DIR/userdata" ;;
            *) grep -oE 'BLOOD_BOILER_READY_[a-f0-9-]+' "$MOCK_DIR/userdata" | sed 's/$/\r/' ;;
        esac ;;
    create-image)
        grep -q 'wait instance-stopped' "$MOCK_DIR/calls"
        [[ $* == *ResourceType=snapshot* && $* == *BloodBoilerImage,Value=ubuntu-26.10-v1* ]]
        echo ami-22222222222222222 ;;
    wait)
        if [[ $3 == image-available && $SCENARIO == slow && ! -e $MOCK_DIR/retry ]]; then
            touch "$MOCK_DIR/retry"
            exit 255
        fi
        if [[ $3 == instance-stopped ]]; then
            grep -q 'stop-instances --instance-ids i-0123456789abcdef0' "$MOCK_DIR/calls"
            [[ $SCENARIO != timeout ]]
        fi ;;
    stop-instances|terminate-instances|delete-security-group) echo True ;;
    *) exit 2 ;;
esac
MOCK
printf '#!/bin/sh\nexit 0\n' > "$tmp/sleep"
chmod +x "$tmp/aws" "$tmp/sleep"

for scenario in success slow failed missing timeout; do
    : > "$tmp/calls"
    status=0
    SCENARIO="$scenario" ./build.sh > "$tmp/out" 2> "$tmp/log" || status=$?
    if [[ $scenario == success || $scenario == slow ]]; then
        if (( status != 0 )); then cat "$tmp/log" >&2; exit 1; fi
        [[ $(cat "$tmp/out") == ami-22222222222222222 ]]
        grep -q 'wait image-available' "$tmp/calls"
        if [[ $scenario == slow ]]; then
            [[ $(grep -c 'wait image-available' "$tmp/calls") == 2 ]]
        fi
        grep -q 'After=cloud-final.service' "$tmp/userdata"
        grep -q 'cloud-init clean' "$tmp/userdata"
        grep -q '^: > /etc/machine-id$' "$tmp/userdata"
        grep -q 'sha256sum -c' "$tmp/userdata"
    else
        [[ $status != 0 && ! -s $tmp/out ]]
        if grep -q 'create-image' "$tmp/calls"; then exit 1; fi
        if [[ $scenario == failed ]]; then
            [[ $(grep -c 'get-console-output' "$tmp/calls") == 1 ]]
        fi
    fi
    grep -q 'terminate-instances --instance-ids i-0123456789abcdef0' "$tmp/calls"
    grep -q 'delete-security-group --group-id sg-0123456789abcdef0' "$tmp/calls"
    echo "PASS  $scenario"
done
