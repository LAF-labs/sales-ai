#!/usr/bin/env bash
# 테스트가 실제로 잡아내는지 확인한다.
# 스키마를 올린 뒤 격리 규칙을 일부러 하나씩 깨고, 격리 테스트가 실패하는지 본다.
# 깨뜨렸는데도 테스트가 통과하면 "NOT CAUGHT"로 표시하고 종료 코드 1을 돌려준다.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PG_BIN="${PG_BIN:-}"
if [[ -n "$PG_BIN" ]]; then export PATH="$PG_BIN:$PATH"; fi

missed=0
i=0
while IFS= read -r MUT; do
  [[ -z "$MUT" || "$MUT" == \#* ]] && continue
  i=$((i + 1))
  WORK="$(mktemp -d)"
  PORT=$((54340 + i))
  initdb -D "$WORK/data" -U postgres --auth=trust -E UTF8 --locale=C >/dev/null
  pg_ctl -D "$WORK/data" -o "-p $PORT -c listen_addresses='' -k $WORK" -l "$WORK/pg.log" -w start >/dev/null
  export PGHOST="$WORK" PGPORT="$PORT" PGUSER=postgres PGDATABASE=postgres
  for f in "$ROOT"/db/schema/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -f "$f" >/dev/null; done
  psql -X -q -v ON_ERROR_STOP=1 -c "$MUT" >/dev/null
  if psql -X -q -v ON_ERROR_STOP=1 -f "$ROOT/db/tests/010_isolation.sql" >/dev/null 2>"$WORK/err"; then
    echo "NOT CAUGHT $i: $MUT"
    missed=$((missed + 1))
  else
    echo "caught $i: $(grep -m1 ERROR "$WORK/err" | cut -c1-140)"
  fi
  pg_ctl -D "$WORK/data" -m immediate stop >/dev/null 2>&1
  rm -rf "$WORK"
done <<'MUTATIONS'
# RLS를 끈다
alter table core.lead no force row level security; alter table core.lead disable row level security;
# 고객사 조건이 없는 정책
drop policy tenant_select on core.call; create policy tenant_select on core.call for select using (true);
# 영업사원 범위 조건을 뺀 정책(고객사 조건은 유지)
drop policy tenant_select on core.transcript; create policy tenant_select on core.transcript for select using (tenant_id = (select app.tenant_id()));
drop policy tenant_select on ai.brief; create policy tenant_select on ai.brief for select using (tenant_id = (select app.tenant_id()));
drop policy tenant_select on core.rep_daily_stats; create policy tenant_select on core.rep_daily_stats for select using (tenant_id = (select app.tenant_id()));
# 분석 역할에 기본 테이블 권한을 준다
grant select on core.lead to app_analytics;
# 분석 역할이 컨텍스트를 바꿀 수 있게 한다
grant execute on function pg_catalog.set_config(text,text,boolean) to app_analytics;
# 외래키에서 tenant_id를 뺀다
alter table core.call drop constraint call_tenant_id_lead_id_fkey; alter table core.call add foreign key (lead_id) references core.lead (id);
# tenant_id 없는 테이블을 추가한다
create table core.newthing (id uuid primary key, note text);
# 반입 구역을 API 역할에 연다
grant usage on schema intake to app_rw; grant select on all tables in schema intake to app_rw;
# 사람의 승인 없이 승인 상태가 되게 한다
alter table kb.proposal drop constraint proposal_check;
# 영업사원이 지식을 쓸 수 있게 한다
drop policy tenant_insert on kb.lesson; create policy tenant_insert on kb.lesson for insert with check (tenant_id = (select app.tenant_id()));
# 전사본을 누구나 쓸 수 있게 한다
drop policy tenant_insert on core.transcript; create policy tenant_insert on core.transcript for insert with check (tenant_id = (select app.tenant_id()));
# 감사 기록을 고칠 수 있게 한다
grant update on core.audit_log to app_rw; create policy tenant_update on core.audit_log for update using (tenant_id = (select app.tenant_id()));
# API 역할이 고객사 목록 전체를 보게 한다
drop policy tenant_self on platform.tenant; create policy tenant_self on platform.tenant for select to app_rw using (true);
# 수신 경로가 다른 고객사의 유입 경로를 가리킬 수 있게 한다
alter table platform.source_route drop constraint source_route_lead_source_fk;
# 틀 질문의 항목 구분을 고유 색인에서 뺀다
drop index ai.judgment_one_current; create unique index judgment_one_current on ai.judgment (tenant_id, subject_type, subject_id, question_key) where is_current;
# 라벨 1차 결과를 영업사원도 보게 한다
drop policy tenant_select on ai.label_pass; create policy tenant_select on ai.label_pass for select using (tenant_id = (select app.tenant_id()));
MUTATIONS

echo "mutations: $i, not caught: $missed"
[[ "$missed" -eq 0 ]]
