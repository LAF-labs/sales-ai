# 임시 Postgres를 띄우고 스키마를 올리는 공용 부분. run.sh와 with_db.sh가 source 한다.
# 부른 쪽이 끝나면 trap으로 지운다. PG_BIN을 주면 그 경로의 initdb, pg_ctl, psql을 쓴다.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
if [[ -n "${PG_BIN:-}" ]]; then export PATH="$PG_BIN:$PATH"; fi

WORK="$(mktemp -d)"
PORT="${PGPORT_TEST:-54329}"
trap 'pg_ctl -D "$WORK/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

initdb -D "$WORK/data" -U postgres --auth=trust -E UTF8 --locale=C >/dev/null
pg_ctl -D "$WORK/data" -o "-p $PORT -c listen_addresses='' -k $WORK" -l "$WORK/pg.log" -w start >/dev/null

export PGHOST="$WORK" PGPORT="$PORT" PGUSER=postgres PGDATABASE=postgres
PSQL="psql -X -q -v ON_ERROR_STOP=1"

createdb sales_ai_test
export PGDATABASE=sales_ai_test

apply_schema() {
  for f in "$ROOT"/db/schema/*.sql; do
    echo "schema: $(basename "$f")"
    $PSQL -o /dev/null -f "$f"
  done
}
