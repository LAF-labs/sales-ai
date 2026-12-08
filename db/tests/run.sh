#!/usr/bin/env bash
# 임시 Postgres를 띄워 스키마를 올리고 격리 테스트를 돌린다.
# 사용: db/tests/run.sh            (PATH에 initdb, pg_ctl, psql이 있어야 한다)
#       PG_BIN=/usr/lib/postgresql/16/bin db/tests/run.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PG_BIN="${PG_BIN:-}"
if [[ -n "$PG_BIN" ]]; then export PATH="$PG_BIN:$PATH"; fi

WORK="$(mktemp -d)"
PORT="${PGPORT_TEST:-54329}"
trap 'pg_ctl -D "$WORK/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

initdb -D "$WORK/data" -U postgres --auth=trust -E UTF8 --locale=C >/dev/null
pg_ctl -D "$WORK/data" -o "-p $PORT -c listen_addresses='' -k $WORK" -l "$WORK/pg.log" -w start >/dev/null

export PGHOST="$WORK" PGPORT="$PORT" PGUSER=postgres PGDATABASE=postgres
PSQL="psql -X -q -v ON_ERROR_STOP=1"

createdb sales_ai_test
export PGDATABASE=sales_ai_test

for f in "$ROOT"/db/schema/*.sql; do
  echo "schema: $(basename "$f")"
  $PSQL -o /dev/null -f "$f"
done

for f in "$ROOT"/db/tests/*.sql; do
  echo "test:   $(basename "$f")"
  $PSQL -o /dev/null -f "$f"
done

echo "OK: 스키마 적용과 격리 테스트 통과"
