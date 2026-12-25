# blood-ssh

A standalone Blood 0.0.21 package for Ed25519 OpenSSH keys and restricted user and host certificates. The import name is `ssh`. Blood implements the wire format and certificate policy. A [small C adapter](ed25519.c) uses OpenSSL 3 libcrypto for key generation, public key derivation, one-shot Ed25519 signing and verification, and random bytes. The library has no runtime dependency on Python, the OpenSSH executables or AWS.

## Build and test

Use Linux x86-64 with Blood 0.0.21, its matching standard library, Clang 16+ and OpenSSL 3 development files. On Ubuntu 24.04 install `libssl-dev`, `openssh-client` and `openssh-server`. Run the following as an unprivileged user from this directory.

```sh
blood pkg fetch
blood test --dev src/
blood check src/
blood lint src/
blood check example/
blood lint example/
mkdir -p ../dist
blood build --release ssh_example.main -o ../dist/ssh-example
./test-openssh.sh ../dist/ssh-example
```

The [example](example/main.blood) is a separate consumer in this workspace. To use the package in another Blood workspace, include this directory as a member and add `Dep { name: "ssh", allow_ffi: true }` to the consumer's dependencies. Provide `ssh.Crypto` at the executable boundary. The library takes keys and times as arguments and does no file or network I/O.

## Issue a certificate

```blood
pub fn issue_user(ca: ssh.PrivateKey, public_line: str, instance: str, now: u64)
    -> str needs { ssh.Crypto } fails { ssh.Error } {
    let subject = ssh.PublicKey.parse(public_line)?
    let claims = ssh.Claims.timed(.User, instance, now, 900, 60)?
    ssh.issue(ca, subject, claims)?.encode()
}
```

`Claims.timed` uses a random 64-bit serial, sets the key ID to the principal and checks time arithmetic. In this example the certificate starts 60 seconds before `now` and expires 900 seconds after it. For Boiler's host certificate use a separate host CA, `.Host` and a 25,200-second lifetime. Each issuance generates a new 32-byte nonce. An explicit [Claims](src/certificate.blood) value supports a caller-selected serial, key ID and absolute times.

The issuer is responsible for authenticating the request, authorizing the subject for the exact principal, selecting the correct CA and enforcing its lifetime limit. Use different signing keys for user and host credentials. Keep the signer separate from account and worker processes.

## Verify a certificate

```blood
pub fn verified_host(cert_line: str, trusted_host_ca: str, instance: str, now: u64)
    -> ssh.PublicKey needs { ssh.Crypto } fails { ssh.Error } {
    let ca = ssh.PublicKey.parse(trusted_host_ca)?
    let cert = ssh.Certificate.parse(cert_line)?
    cert.verify(ca, .Host, instance, now)?.subject
}
```

Parsing checks structure only. Verification checks the original signed bytes, the independently supplied CA, certificate role, exact principal and Unix time. The start time is inclusive and expiry is exclusive. The returned `Verified` contains the certified public key and authenticated claims. A caller must still check any applicable revocation policy and proof of possession. OpenSSH handles the latter during a real SSH handshake.

## Key handling and supported profile

- `PrivateKey.generate()`, `PrivateKey.parse(pem)`, `key.encode()`, `key.public_key()` and `key.clear()` handle one unencrypted Ed25519 key in the OpenSSH v1 format. Import validates both check integers, padding and public key copies against the seed. It accepts LF or CRLF and discards comments. Encrypted keys, other key types and multi-key bundles are rejected.
- Use `defer key.clear()` for each owned private key. Avoid cloning secrets. Wipe private input and output strings with `defer std.text.zeroize(mut pem)`. Clearing a key cannot erase other copies or data already written to files. The example's `generate` command writes an unencrypted key to standard output. Use a protected destination and a restrictive umask.
- The wire algorithms are `ssh-ed25519` and `ssh-ed25519-cert-v01@openssh.com`. The certificate profile accepts one nonempty principal, one 32-byte nonce, and empty critical options, extensions and reserved fields. The key ID and principal are printable UTF-8 up to 1,024 bytes each. Public lines are limited to 64 KiB and private files to 16 KiB. Comments on public lines are dropped.
- OpenSSH normally adds permissions to user certificates. When issuing a compatible credential with `ssh-keygen`, use `-O clear` and one explicit principal. Certificates with unsupported permissions or constraints are rejected.

## Verification scope

Four bounded models run with `blood test --dev src/`. All 19 deliberately broken variants must produce counterexamples.

| Model | What it checks |
| --- | --- |
| [Policy](src/policy_tests.blood) | Issuance and verification respect the trusted CA, signature status, role, principal and validity interval. The model takes signature validity as an input. |
| [Wire format](src/wire_model_tests.blood) | Four issued certificates round-trip with their original claims, keys, signed bytes and signature. Every nonempty combination of critical options, extensions and reserved data is rejected. |
| [Key lifecycle](src/key_model_tests.blood) | Signing and export work before clearing and fail after one or two clears. The model uses observations from real key operations and stores no secret bytes. It does not verify physical memory erasure or clear independent copies. |
| [Validity arithmetic](src/window_model_tests.blood) | Across 216 boundary cases, both offsets must be exact. Zero lifetimes, backdating before the epoch and expiry beyond the maximum Unix timestamp must fail. |

The native tests include an Ed25519 reference vector, malformed keys, every truncated prefix and a bit change at every byte position of a sample certificate. The [OpenSSH fixture](test-openssh.sh) exchanges keys and certificates in both directions, then uses a temporary loopback SSH daemon to require both Blood-issued certificates. It rejects missing trust, raw-key fallback, wrong identity, tampering and unsupported certificate fields.
