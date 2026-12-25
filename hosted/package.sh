#!/usr/bin/env bash
# Build the gateway, Blood control binary, and standalone Python signer.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
stage=$(mktemp -d)
trap 'rm -rf -- "$stage" "$stage.zip"' EXIT
mkdir -p dist
blood=${BLOOD_REAL:-blood}
(cd gateway && "$blood" pkg fetch && "$blood" build --release gateway.main -o ../dist/gateway)
(cd hosted && "$blood" pkg fetch && "$blood" build --release control.main -o ../dist/control)
python3 -m pip install --disable-pip-version-check --only-binary=:all: --no-compile \
    --platform manylinux_2_28_x86_64 --platform manylinux2014_x86_64 \
    --python-version 3.12 --implementation cp --abi cp312 --target "$stage" -r hosted/requirements.txt
cp hosted/api/sign.py "$stage/"
(cd "$stage" && zip -qr "$stage.zip" .)
mv "$stage.zip" "$root/dist/hosted.zip"
