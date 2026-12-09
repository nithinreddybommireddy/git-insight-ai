#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../../.." && pwd)
container=$(docker run --detach --rm --network none   -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17-alpine)
trap 'docker stop "$container" >/dev/null' EXIT
psql_fixture() {
  docker exec -i "$container" psql -X -U postgres -v ON_ERROR_STOP=1 "$@"
}
for (( i = 0; i < 60; i++ )); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

docker cp "$root/database/restoration/." "$container:/tmp/restoration"
docker cp "$root/auth-service/src/main/resources/db/migration/V1__initial_schema.sql"   "$container:/tmp/restoration/test/auth-initial.sql"
docker cp "$root/github-service/src/main/resources/db/migration/V1__initial_schema.sql"   "$container:/tmp/restoration/test/github-initial.sql"
psql_fixture -f /tmp/restoration/test/fixture.sql

expect_failure() {
  local message=$1
  shift
  local result
  if result=$(psql_fixture "$@" 2>&1); then
    echo "Expected the migration to fail" >&2
    return 1
  fi
  if [[ $result != *"$message"* ]]; then
    printf '%s\n' "$result" >&2
    return 1
  fi
}

restore=(-f /tmp/restoration/restore.sql)
decisions=(-v decisions=/tmp/restoration/test/decisions.sql)
expect_failure 'approvals are incomplete' "${restore[@]}"
psql_fixture "${decisions[@]}" "${restore[@]}"
psql_fixture -f /tmp/restoration/test/verify-rollback.sql
psql_fixture -v apply=true "${decisions[@]}" "${restore[@]}"
psql_fixture -f /tmp/restoration/runtime-grants.sql
psql_fixture -f /tmp/restoration/test/verify.sql
expect_failure 'restoration_history_pkey' -v apply=true "${decisions[@]}" "${restore[@]}"
echo "Schema restoration regression passed"
