#!/usr/bin/env bash
# Apply all migrations to a throwaway Postgres and run the behaviour tests.
# Needs Postgres 15+ binaries on PATH (initdb, pg_ctl, psql). No Docker needed.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MIGRATIONS="$HERE/../migrations"
WORK="$(mktemp -d)"
DATA="$WORK/data"
PORT="${PGPORT_TEST:-54329}"
SOCK="$WORK/sock"
mkdir -p "$SOCK"

cleanup() { pg_ctl -D "$DATA" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

initdb -D "$DATA" -U postgres --auth=trust >/dev/null
pg_ctl -D "$DATA" -o "-p $PORT -k $SOCK -c listen_addresses=''" -l "$WORK/log" -w start >/dev/null

PSQL=(psql -h "$SOCK" -p "$PORT" -U postgres -d postgres -v ON_ERROR_STOP=1 -q)

"${PSQL[@]}" -f "$HERE/00_supabase_stub.sql"
for f in "$MIGRATIONS"/*.sql; do
  echo "migrate: $(basename "$f")"
  "${PSQL[@]}" -f "$f"
done
"${PSQL[@]}" -f "$HERE/10_schema_test.sql"

echo "seed: applying twice (must be idempotent)"
"${PSQL[@]}" -f "$HERE/../seed/seed.sql"
"${PSQL[@]}" -f "$HERE/../seed/seed.sql"
"${PSQL[@]}" -c "do \$\$ begin
  assert (select count(*) from routes where id like 'route-%') = 3, 'routes';
  assert (select count(*) from timetable where route_id like 'route-%' and not is_placeholder) = 0, 'non-placeholder rows';
  assert (select count(*) from timetable where route_id like 'route-%') > 100, 'timetable rows';
  assert (select route_ids from stops where id = 'bellville-campus') = array['route-a','route-b'], 'route_ids';
  assert (select min(departure_time) from timetable where route_id = 'route-a') = '06:30', 'first departure';
end \$\$;" && echo "SEED OK"
