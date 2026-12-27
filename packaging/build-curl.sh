#!/usr/bin/env bash
# Stage PIC libcurl for Linux x86-64. Keep OpenSSL dynamically linked so
# downloaded executables use the host's security updates and trust store.
set -euo pipefail
prefix=${1:?expected an absolute staging directory}
[[ $prefix == /* ]]
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL --retry 4 https://curl.se/download/curl-8.21.0.tar.xz -o curl.tar.xz
echo 'aa1b66a70eace83dc624508745646c08ae561de512ab403adffb93ac87fc72e6  curl.tar.xz' | sha256sum -c -
tar -xf curl.tar.xz --strip-components=1
./configure --prefix=/opt/blood/curl --with-openssl --disable-shared --enable-static --with-pic \
  --without-libpsl --without-libidn2 --without-libssh2 --without-nghttp2 --without-zlib \
  --without-brotli --without-zstd --without-gssapi --disable-ldap --disable-ldaps \
  --without-ca-bundle --without-ca-path --with-ca-fallback --disable-docs
make -C lib -j"$(nproc)" libcurl.la
install -Dm644 lib/.libs/libcurl.a "$prefix/lib/libcurl.a"
install -Dm644 -t "$prefix/include/curl" include/curl/*.h
install -Dm644 COPYING "$prefix/COPYING"
