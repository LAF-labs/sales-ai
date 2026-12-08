#!/usr/bin/env bash
# 임시 Postgres를 띄워 스키마를 올리고 격리 테스트를 돌린다.
# 사용: db/tests/run.sh            (PATH에 initdb, pg_ctl, psql이 있어야 한다)
#       PG_BIN=/usr/lib/postgresql/16/bin db/tests/run.sh
set -euo pipefail
source "$(dirname "$0")/lib/cluster.sh"

apply_schema
for f in "$ROOT"/db/tests/*.sql; do
  echo "test:   $(basename "$f")"
  $PSQL -o /dev/null -f "$f"
done

echo "OK: 스키마 적용과 격리 테스트 통과"
