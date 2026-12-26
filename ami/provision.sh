#!/bin/bash
# EC2 user data. build.sh appends its success marker after the final cleanup.
set -euo pipefail
: "${BLOOD_AMI_BUILD:?Run ami/build.sh instead}"
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 26.10 && $(uname -m) == x86_64 ]]

export DEBIAN_FRONTEND=noninteractive
work=$(mktemp -d)
cd "$work"

# Refresh packages by rebuilding the image. Running upgrades on a worker
# could change compilers or headers after we fingerprint its cache.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer
systemctl mask --runtime tailscaled.service
curl -fsSL --retry 4 https://pkgs.tailscale.com/stable/ubuntu/stonking.noarmor.gpg -o tailscale.gpg
echo '3e03dacf222698c60b8e2f990b809ca1b3e104de127767864284e6c228f1fb39  tailscale.gpg' | sha256sum -c -
install -m 0644 tailscale.gpg /usr/share/keyrings/tailscale.gpg
echo 'deb [signed-by=/usr/share/keyrings/tailscale.gpg] https://pkgs.tailscale.com/stable/ubuntu stonking main' > /etc/apt/sources.list.d/tailscale.list
apt-get -o Acquire::Retries=4 -o APT::Update::Error-Mode=any update
apt-get -o Acquire::Retries=4 -o DPkg::Lock::Timeout=120 -y --with-new-pkgs upgrade
apt-get -o Acquire::Retries=4 -o DPkg::Lock::Timeout=120 -y --no-install-recommends install \
  dbus-user-session tailscale rsync tar zstd unzip clang lld build-essential git \
  libcurl4-openssl-dev pkg-config libssl-dev btop jq ripgrep
systemctl unmask --runtime tailscaled.service
systemctl disable --now tailscaled.service

curl -fsSL --retry 4 https://static.rust-lang.org/rustup/archive/1.29.2/x86_64-unknown-linux-gnu/rustup-init -o rustup-init
echo '5be191e8c70a5007074254cb74d78dbfdd25cd5a61c27de7b8e5410122ec24f4  rustup-init' | sha256sum -c -
install -m 0755 rustup-init /usr/local/bin/rustup-init

curl -fsSL --retry 4 https://github.com/mozilla/sccache/releases/download/v0.23.0/sccache-v0.23.0-x86_64-unknown-linux-musl.tar.gz -o sccache.tar.gz
echo '14a7dbbc66390341a5107c442d01e2c79b384d9730eaa5e480c7fbb75133fecb  sccache.tar.gz' | sha256sum -c -
tar -xzf sccache.tar.gz --strip-components=1 sccache-v0.23.0-x86_64-unknown-linux-musl/sccache
install -m 0755 sccache /usr/local/bin/sccache

curl -fsSL --retry 4 https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.38.0.zip -o aws.zip
echo 'cb037d35cca5cefc3eb89ebabc471a0b4e4fe44135b72228c7eb0da2d2fae9f6  aws.zip' | sha256sum -c -
unzip -q aws.zip
./aws/install

# Worker cloud-init writes the environment and enables units only after
# mounting the instance store and verifying this deployment's S3 artifacts.
mkdir -p /etc/systemd/system/user@.service.d
cat > /etc/systemd/system/user@.service.d/blood.conf <<'UNIT'
[Service]
Delegate=cpu memory pids
UNIT

cat > /etc/systemd/system/blood-checkpoint.timer <<'UNIT'
[Unit]
Description=Check for a quiet Blood cache every ten minutes

[Timer]
OnActiveSec=10min
OnUnitInactiveSec=10min

[Install]
WantedBy=timers.target
UNIT

cat > /etc/systemd/system/blood-checkpoint.service <<'UNIT'
[Unit]
Description=Checkpoint Blood caches to S3
After=blood-worker.service
ConditionPathIsMountPoint=/srv/blood

[Service]
Type=oneshot
User=builder
WorkingDirectory=/srv/blood
EnvironmentFile=/etc/blood-worker.env
ExecStart=/usr/local/bin/blood-worker checkpoint
TimeoutStartSec=5min
UMask=0077
UNIT

cat > /etc/systemd/system/blood-worker.service <<'UNIT'
[Unit]
Description=Blood build worker
After=network-online.target tailscaled.service
Wants=network-online.target
Requires=blood-tailnet.service
RequiresMountsFor=/srv/blood
ConditionPathIsMountPoint=/srv/blood

[Service]
User=builder
WorkingDirectory=/srv/blood
EnvironmentFile=/etc/blood-worker.env
ExecStart=/usr/local/bin/blood-worker serve
Restart=on-failure
RestartSec=10
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT

cat > /etc/systemd/system/blood-tailnet.service <<'UNIT'
[Unit]
Description=Join the ephemeral Blood Boiler to the tailnet
Wants=network-online.target
After=network-online.target tailscaled.service
Requires=tailscaled.service
Before=blood-worker.service

[Service]
Type=oneshot
RemainAfterExit=yes
EnvironmentFile=/etc/blood-worker.env
ExecStart=/usr/bin/tailscale up --ssh --auth-exchange-attempts=4 --hostname=${BLOOD_CONTROLLER} --advertise-tags=tag:blood-boiler --client-id=${TAILSCALE_CLIENT_ID}?ephemeral=true&preauthorized=true --audience=${TAILSCALE_AUDIENCE}
ExecStop=/usr/bin/tailscale logout
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
UNIT

# Fail the bake on a broken compiler, linker, native dependencies or tools.
printf '#include <curl/curl.h>\n#include <openssl/ssl.h>\nint main(void) { return 0; }\n' |
  clang -fuse-ld=lld -x c - -lcurl -lssl -lcrypto -o smoke
./smoke
rustup-init --version
sccache --version
aws --version
tailscale version
rsync --version
tar --zstd -cf smoke.tar.zst smoke
tar --zstd -df smoke.tar.zst
echo ubuntu-26.10-v1 > /etc/blood-boiler-image

# Reset per-machine state before imaging. The builder has no instance
# profile, SSH key pair, worker environment or Tailscale credentials.
cd /
rm -rf "$work"
apt-get clean
rm -rf /var/lib/apt/lists/* /var/lib/tailscale /var/cache/tailscale
rm -f /etc/ssh/ssh_host_* /root/.ssh/authorized_keys /home/ubuntu/.ssh/authorized_keys
systemctl stop systemd-random-seed.service
rm -f /var/lib/systemd/random-seed
systemctl stop snap.amazon-ssm-agent.amazon-ssm-agent.service 2>/dev/null || true
rm -rf /var/lib/amazon/ssm
journalctl --relinquish-var
rm -rf /var/log/journal/*
cloud-init clean --logs --seed --configs network
# An empty file generates a new ID without systemd's first-boot preset-all,
# which would re-enable the worker services and apt update timers.
mkdir -p /var/lib/dbus
rm -f /var/lib/dbus/machine-id
ln -s /etc/machine-id /var/lib/dbus/machine-id
: > /etc/machine-id
