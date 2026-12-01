#!/usr/bin/env bash
# Run from the repository root. The disposable database has no published port.
set -euo pipefail
db=$(docker run --rm -d --network none -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17)
trap 'docker rm -f "$db" >/dev/null' EXIT
sql() { docker exec -i "$db" psql -X -U postgres -v ON_ERROR_STOP=1 "$@"; }

# TCP loopback becomes available only after the image finishes its init scripts.
for ((attempt=0; attempt<60; attempt++)); do
  if docker exec "$db" pg_isready -q -h 127.0.0.1 -U postgres; then break; fi
  sleep 1
done
docker exec "$db" pg_isready -q -h 127.0.0.1 -U postgres
sql < tests/auth-stub.sql
sql -c "insert into auth.users values ('00000000-0000-0000-0000-000000000001')"
sql < supabase/migrations/202610070001_t05_trip_storage.sql
sql < supabase/migrations/202610070002_revision_guards.sql
# This user already has a managed profile when the backfill runs.
sql -c "insert into auth.users values ('00000000-0000-0000-0000-000000000002');
        update user_profiles set tier='paid1', is_admin=true where user_id='00000000-0000-0000-0000-000000000002'"
sql < supabase/migrations/202612010001_backfill_user_profiles.sql
sql < supabase/migrations/202612010001_backfill_user_profiles.sql
sql < tests/postgres-races.sql
