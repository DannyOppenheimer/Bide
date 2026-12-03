#!/usr/bin/env bash
#
# Applies every migration to a temporary PostgreSQL instance and tests RLS as
# real users. The local Supabase stub provides the auth schema and roles, so
# Docker is the only dependency.
#
# Usage: ./run-tests.sh

set -euo pipefail

CONTAINER=bide-rls-test
IMAGE=postgres:16-alpine
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cleanup() { docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

echo "==> starting $IMAGE"
docker run -d --name "$CONTAINER" \
  -e POSTGRES_PASSWORD=postgres \
  -e POSTGRES_DB=bide \
  -v "$ROOT":/bide \
  "$IMAGE" >/dev/null

# The image answers pg_isready during its first-start setup, then restarts
# the server; wait for the setup to finish before asking.
for _ in $(seq 1 60); do
  docker logs "$CONTAINER" 2>&1 | grep -q "init process complete" \
    && docker exec "$CONTAINER" pg_isready -U postgres >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$CONTAINER" pg_isready -U postgres >/dev/null 2>&1 || {
  echo "postgres never became ready" >&2
  exit 1
}

# Load the Supabase stub, ordered migrations, then the assertions.
files=(-f /bide/tests/00_supabase_stub.sql)
for migration in "$ROOT"/supabase/migrations/*.sql; do
  files+=(-f "/bide/supabase/migrations/$(basename "$migration")")
  echo "==> migration $(basename "$migration")"
done
files+=(-f /bide/tests/01_rls_tests.sql)

docker exec "$CONTAINER" psql -U postgres -d bide -v ON_ERROR_STOP=1 -q "${files[@]}"
