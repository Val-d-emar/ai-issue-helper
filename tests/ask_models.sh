#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091
set -a && source ./.env && set +a
curl -sS "${AI_API_BASE_URL%/}/models" \
    -H "Authorization: Bearer ${AI_API_KEY}" | jq -r ".data[].id" | sort
