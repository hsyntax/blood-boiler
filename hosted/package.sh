#!/usr/bin/env bash
# Build the gateway, Blood control binary, and isolated Blood signer.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
blood=${BLOOD_REAL:-blood}
(cd gateway && "$blood" pkg fetch && "$blood" build --release gateway.main -o ../dist/gateway)
(cd hosted && "$blood" pkg fetch && "$blood" build --release control.main -o ../dist/control)
(cd hosted && "$blood" build --release control.signer.main -o ../dist/signer)
