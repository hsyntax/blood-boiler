#!/usr/bin/env bash
# Use a disposable, loopback-only DynamoDB Local with the same transactions as AWS.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z ${DYNAMO_LOCAL:-} ]]; then
    runtime=${CONTAINER_RUNTIME:-docker}
    id=$("$runtime" run --rm -d -p 127.0.0.1::8000 docker.io/amazon/dynamodb-local:latest -jar DynamoDBLocal.jar -inMemory -sharedDb)
    trap '"$runtime" stop "$id" >/dev/null' EXIT
    DYNAMO_LOCAL="http://$("$runtime" port "$id" 8000/tcp | head -1)"
    export DYNAMO_LOCAL
fi
[[ $DYNAMO_LOCAL =~ ^http://127\.0\.0\.1:[0-9]+$ ]]
for _ in {1..60}; do
    if curl -s -o /dev/null "$DYNAMO_LOCAL"; then break; fi
    sleep 1
done
"${PYTHON:-/usr/bin/python3}" -m unittest discover -s hosted/tests -v
