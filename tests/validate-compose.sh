#!/usr/bin/env bash
# Validates compose.yaml for every TLS mode with a sample
# environment (no containers are started). Used by CI and locally.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SAMPLE="$ROOT/tests/sample.env"
fail=0
for tls in local cloud; do
    profiles=s3
    [[ $tls == cloud ]] && profiles=s3,cloud
    services=$(COMPOSE_PROFILES="$profiles" PNEX_TLS_MODE="$tls" \
        docker compose --project-directory "$ROOT" -f "$ROOT/compose.yaml" \
        --env-file "$SAMPLE" config --services 2>&1) || {
        echo "FAIL tls=$tls"
        echo "$services"
        fail=1
        continue
    }
    echo "OK   tls=$tls: $(echo "$services" | sort | tr '\n' ' ')"
done
exit $fail
