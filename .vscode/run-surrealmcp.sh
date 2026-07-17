#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)
set -a && source "$SCRIPT_DIR/../.env" && set +a
# Passing --ns/--db would restrict MCP to one namespace/database. Leave them
# unset so the MCP client can switch contexts explicitly.
exec docker run --rm -i \
  --network host \
  --pull always \
  surrealdb/surrealmcp:latest \
  start \
  --endpoint http://127.0.0.1:8000 \
  --user "$SURREAL_USER" \
  --pass "$SURREAL_PASS"