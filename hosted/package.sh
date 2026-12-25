#!/usr/bin/env bash
# Build a Linux x86-64 Lambda zip with boto3 and binary cryptography wheels.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
stage=$(mktemp -d)
trap 'rm -rf -- "$stage" "$stage.zip"' EXIT
mkdir -p dist
export BOILER_REMOTE=never
blood=${BLOOD_REAL:-$HOME/.blood/bin/blood}
(cd gateway && "$blood" pkg fetch && "$blood" build --release gateway.main -o ../dist/gateway)
python3 -m pip install --disable-pip-version-check --only-binary=:all: --no-compile \
    --platform manylinux_2_28_x86_64 --platform manylinux2014_x86_64 \
    --python-version 3.12 --implementation cp --abi cp312 --target "$stage" -r hosted/requirements.txt
cp hosted/api/*.py "$stage/"
(cd "$stage" && zip -qr "$stage.zip" .)
mv "$stage.zip" "$root/dist/hosted.zip"
