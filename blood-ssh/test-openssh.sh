#!/usr/bin/env bash
# Use an isolated, unprivileged OpenSSH server. No SSH agent or existing keys.
set -euo pipefail
umask 077
export LC_ALL=C
if [[ $# != 1 || ! -x $1 || $EUID == 0 ]]; then
    echo "Run $0 PATH_TO_EXAMPLE_BINARY as a regular user" >&2
    exit 2
fi
cli=$(realpath -- "$1")
d=$(mktemp -d /tmp/blood-ssh.XXXXXXXX)
cleanup() {
    if [[ -n ${daemon:-} ]]; then
        kill "$daemon" 2>/dev/null || true
        wait "$daemon" 2>/dev/null || true
    fi
    rm -rf -- "$d"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
cd "$d"
reject() {
    local status=0
    "$@" >out 2>err || status=$?
    if ((status == 0 || (status >= 126 && status != 255))); then
        echo "Expected rejection from $* (exit $status)" >&2
        cat err >&2
        exit 1
    fi
}

# Both libraries must read each other's unencrypted CA and subject keys.
for key in user_ca host; do "$cli" generate >"$key"; done
for key in host_ca user; do ssh-keygen -q -t ed25519 -N '' -f "$key"; done
for key in user_ca host_ca user host; do
    "$cli" public "$key" >"$key.pub"
    ssh-keygen -y -P '' -f "$key" | cut -d' ' -f1,2 >expected
    cmp "$key.pub" expected
done
ssh-keygen -q -t ed25519 -a 1 -N test-only -f encrypted
reject "$cli" public encrypted

login=$(id -un)
alias_name=i-0123456789abcdef0
now=$(date +%s)
start=$((now - 60))
end=$((now + 900))
for kind in user host; do
    principal=$login
    other=host
    options=(-O clear)
    if [[ $kind == host ]]; then
        principal=$alias_name
        other=user
        options=(-h)
    fi
    ca=${kind}_ca
    "$cli" sign "$kind" "$ca" "$kind.pub" "$principal" 1399 "$start" "$end" >"$kind.crt"
    ssh-keygen -L -f "$kind.crt" >details
    grep -Fq "Type: ssh-ed25519-cert-v01@openssh.com $kind certificate" details
    grep -Fq 'Serial: 1399' details
    grep -Fq 'Critical Options: (none)' details
    grep -Fq 'Extensions: (none)' details
    verify=("$cli" verify "$kind" "$ca.pub")
    for t in "$start" "$((end - 1))"; do
        "${verify[@]}" "$kind.crt" "$principal" "$t" >certified
        cmp "$kind.pub" certified
    done
    reject "${verify[@]}" "$kind.crt" "$principal" "$((start - 1))"
    reject "${verify[@]}" "$kind.crt" "$principal" "$end"
    reject "${verify[@]}" "$kind.crt" other-principal "$now"
    reject "$cli" verify "$other" "$ca.pub" "$kind.crt" "$principal" "$now"
    reject "$cli" verify "$kind" "${other}_ca.pub" "$kind.crt" "$principal" "$now"

    ssh-keygen -q -s "$ca" "${options[@]}" -I "$principal" -n "$principal" -V -1m:+15m "$kind.pub"
    mv "$kind-cert.pub" reference.crt
    "${verify[@]}" reference.crt "$principal" "$now" >certified
    cmp "$kind.pub" certified
    # Change a signature byte without changing the base64 padding or wire lengths.
    awk '{ i = length($2) - 8; c = substr($2, i, 1) == "A" ? "B" : "A";
           print $1, substr($2, 1, i - 1) c substr($2, i + 1) }' reference.crt >tampered.crt
    reject "${verify[@]}" tampered.crt "$principal" "$now"
done

# Default user certificates grant PTY and forwarding permissions.
ssh-keygen -q -s user_ca -I "$login" -n "$login" -V -1m:+15m user.pub
mv user-cert.pub unrestricted.crt
reject "$cli" verify user user_ca.pub unrestricted.crt "$login" "$now"

# Even a valid signature cannot bypass the restricted certificate profile.
for mode in unrestricted-principals multiple-principals force-command; do
    case "$mode" in
        unrestricted-principals) options=() ;;
        multiple-principals) options=(-n "$login,another-principal") ;;
        force-command) options=(-n "$login" -O force-command=true) ;;
    esac
    ssh-keygen -q -s user_ca -I "$login" -O clear "${options[@]}" -V -1m:+15m user.pub
    mv user-cert.pub "$mode.crt"
    reject "$cli" verify user user_ca.pub "$mode.crt" "$login" "$now"
done

# Only the Blood-issued host and user certificates can complete this handshake.
printf '@cert-authority %s %s\n' "$alias_name" "$(cat host_ca.pub)" >known_hosts
cat >sshd_config <<CONFIG
ListenAddress 127.0.0.1
PidFile $d/sshd.pid
AllowUsers $login
HostKey $d/host
HostCertificate $d/host.crt
TrustedUserCAKeys $d/user_ca.pub
AuthorizedKeysFile none
AuthenticationMethods publickey
PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
DisableForwarding yes
PermitUserRC no
PermitTTY no
ForceCommand echo authenticated
CONFIG
for _ in {1..5}; do
    port=$((32768 + RANDOM))
    /usr/sbin/sshd -D -e -f "$d/sshd_config" -p "$port" >daemon.log 2>&1 &
    daemon=$!
    for _ in {1..100}; do
        if [[ -s sshd.pid ]] || ! kill -0 "$daemon" 2>/dev/null; then break; fi
        sleep 0.05
    done
    if [[ -s sshd.pid ]]; then break; fi
    if ! grep -q 'Address already in use' daemon.log; then cat daemon.log >&2; exit 1; fi
    wait "$daemon" || true
    daemon=
done
[[ -s sshd.pid ]] || { cat daemon.log >&2; exit 1; }
client=(ssh -F /dev/null -T -n -p "$port" -l "$login" -i "$d/user"
    -o BatchMode=yes -o IdentityAgent=none -o IdentitiesOnly=yes -o ConnectTimeout=5
    -o HostKeyAlgorithms=ssh-ed25519-cert-v01@openssh.com -o HostKeyAlias="$alias_name"
    -o StrictHostKeyChecking=yes -o GlobalKnownHostsFile=/dev/null)
reject "${client[@]}" -o UserKnownHostsFile="$d/known_hosts" -o CertificateFile=none 127.0.0.1
reject "${client[@]}" -o UserKnownHostsFile=/dev/null -o CertificateFile="$d/user.crt" 127.0.0.1
"${client[@]}" -o UserKnownHostsFile="$d/known_hosts" -o CertificateFile="$d/user.crt" 127.0.0.1 >result ||
    { cat daemon.log >&2; exit 1; }
grep -qx authenticated result
echo 'OpenSSH key and certificate interchange and loopback authentication passed.'
