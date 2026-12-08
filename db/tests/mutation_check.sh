#!/usr/bin/env bash
# 테스트가 실제로 잡아내는지 확인한다.
# 스키마를 올린 뒤 규칙을 일부러 하나씩 깨고, 테스트(db/tests/*.sql) 가운데 하나라도 실패하는지 본다.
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
  ok=1
  for t in "$ROOT"/db/tests/*.sql; do
    if ! psql -X -q -v ON_ERROR_STOP=1 -o /dev/null -f "$t" >/dev/null 2>"$WORK/err"; then ok=0; break; fi
  done
  if [[ "$ok" -eq 1 ]]; then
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
# 판단 문서를 영업사원도 보게 한다
drop policy tenant_select on ai.judge_pass; create policy tenant_select on ai.judge_pass for select using (tenant_id = (select app.tenant_id()));
# 컨텍스트 서명을 검사하지 않는다(형식만 맞으면 통과)
create or replace function app.tenant_id() returns uuid language sql stable security definer set search_path = pg_catalog, pg_temp as $$ select app.ctx_part(3)::uuid $$;
# 응용 역할에 서명 키를 읽게 한다
grant select on app.context_key to app_rw;
# 영업사원이 아무 연락처의 카드 사실이나 고칠 수 있게 한다
drop policy tenant_insert on ai.correction; create policy tenant_insert on ai.correction for insert with check (tenant_id = (select app.tenant_id()) and membership_id = (select app.membership_id()));
# 고객 카드를 고객사 전원이 보게 한다
drop policy tenant_select on ai.customer_card; create policy tenant_select on ai.customer_card for select using (tenant_id = (select app.tenant_id()));
# 통화의 Jev 1차 판단을 항목 행으로 넣을 수 있게 한다
alter table ai.judgment drop constraint judgment_call_jev_in_pass;
# 저장 전 사실 정리를 끈다
drop trigger call_analysis_normalize on ai.call_analysis;
# 개인정보 항목을 추출 대상으로 둘 수 있게 한다
alter table core.custom_field_def drop constraint custom_field_fact_not_pii;
# 사실 항목 상한을 없앤다
drop trigger custom_field_fact_cap on core.custom_field_def;
# 응용이 작업 큐를 직접 읽게 한다
grant select on platform.job to app_rw;
# 같은 대상의 대기 작업을 하나로 합치지 않는다
drop index platform.job_queued_once;
# 작업 오류 칸에 아무 글이나 넣을 수 있게 한다
alter table platform.job drop constraint job_last_error_check;
# 경로표 관문을 끈다
drop trigger prompt_route_guard on platform.prompt_route;
# 응용이 결정 난수의 비밀값을 읽게 한다
grant select on app.tenant_seed to app_rw;
# 결정 난수가 고객사 비밀값을 쓰지 않는다
create or replace function app.decision_draw(p_kind text, p_subject uuid, p_seq int) returns double precision language sql stable security definer set search_path = pg_catalog, app, ext as $$ select ('x' || substr(encode(ext.digest(p_kind || '|' || p_subject::text || '|' || p_seq::text, 'sha256'), 'hex'), 1, 13))::bit(52)::bigint::double precision / 4503599627370496.0 $$;
# 같은 입력의 단계 정본을 여럿 둘 수 있게 한다
drop index ai.stage_run_canonical;
# 실행 기록을 영업사원도 보게 한다
drop policy tenant_select on ai.stage_run; create policy tenant_select on ai.stage_run for select using (tenant_id = (select app.tenant_id()));
# 같은 입력에 결정을 여럿 둘 수 있게 한다
alter table ai.decision drop constraint decision_tenant_id_kind_lead_id_input_hash_key;
# 확인 카드를 누구나 만들고 대신 답할 수 있게 한다
drop trigger confirmation_card_guard on ai.confirmation_card;
# 짚을 포인트의 근거 검사를 끈다
drop trigger next_point_normalize on ai.next_point;
# 그림자 포인트를 영업사원도 보게 한다
drop policy tenant_select on ai.next_point; create policy tenant_select on ai.next_point for select using (tenant_id = (select app.tenant_id()) and exists (select 1 from core.lead l where l.tenant_id = next_point.tenant_id and l.id = next_point.lead_id));
# 출처 없는 브리프 칸을 받는다
alter table ai.brief drop constraint brief_content_check;
# 대조군 브리프에 포인트를 넣을 수 있게 한다
alter table ai.brief drop constraint brief_check2;
# 남의 이름으로 도움 됨을 남길 수 있게 한다
drop policy tenant_insert on ai.brief_feedback; create policy tenant_insert on ai.brief_feedback for insert with check (tenant_id = (select app.tenant_id()));
# 업종 집계에서 한 곳의 비중 상한을 없앤다
create or replace function platform.capped_mean(p_rates double precision[], p_weights double precision[], p_cap double precision) returns double precision language sql immutable as $$ select case when cardinality(p_rates) * p_cap < 1 - 1e-9 then null else (select sum(r * w) / sum(w) from unnest(p_rates, p_weights) as x(r, w)) end $$;
# 응용 역할이 업종 집계를 부를 수 있게 한다
grant execute on function platform.refresh_industry_priors(date) to app_rw;
# 집계 전용 역할을 응용 역할에 준다
grant app_aggregate to app_rw;
# 영업사원이 연결률 스냅숏을 쓸 수 있게 한다
drop policy tenant_insert on core.connect_stat; create policy tenant_insert on core.connect_stat for insert with check (tenant_id = (select app.tenant_id()));
# 광고 사건을 같은 단계에 여러 번 만들 수 있게 한다
alter table core.ad_feedback_event drop constraint ad_feedback_event_tenant_id_lead_id_stage_key;
# 광고 응답 칸에 아무 글이나 넣을 수 있게 한다
alter table core.ad_feedback_event drop constraint ad_feedback_event_response_code_check;
# 개선 후보를 영업사원도 보게 한다
drop policy tenant_select on kb.loop_candidate; create policy tenant_select on kb.loop_candidate for select using (tenant_id = (select app.tenant_id()));
# 그림자 분석을 영업사원도 보게 한다
drop policy tenant_select on ai.call_analysis; create policy tenant_select on ai.call_analysis for select using (tenant_id = (select app.tenant_id()) and exists (select 1 from core.lead l where l.tenant_id = call_analysis.tenant_id and l.id = call_analysis.lead_id));
# 모델 배치 기록을 영업사원도 보게 한다
drop policy tenant_select on ai.model_batch; create policy tenant_select on ai.model_batch for select using (tenant_id = (select app.tenant_id()));
# 통화 분류가 사람이 정한 결과를 덮는다
create or replace function core.label_call(p_call_id uuid, p_class text, p_outcome text, p_source text) returns int language plpgsql as $$ declare v_lead uuid; v_round int; v_start timestamptz; begin if not app.is_system() then raise exception 'system' using errcode = '42501'; end if; if p_source is not null and p_source not in ('jev', 'llm', 'rule') then raise exception 'source' using errcode = '22023'; end if; select k.lead_id, k.round_no, k.started_at into v_lead, v_round, v_start from core.call k where k.tenant_id = app.tenant_id() and k.id = p_call_id for update; if not found then return null; end if; update core.call k set conversation_class = p_class, outcome = p_outcome, outcome_source = case when p_outcome is null then null else p_source end where k.tenant_id = app.tenant_id() and k.id = p_call_id; if p_class = 'conversation' and v_round is null then update core.lead l set round_count = l.round_count + 1, status = case when l.status = 'assigned' then 'in_progress' else l.status end, first_call_at = coalesce(l.first_call_at, v_start) where l.tenant_id = app.tenant_id() and l.id = v_lead returning l.round_count into v_round; update core.call set round_no = v_round where tenant_id = app.tenant_id() and id = p_call_id; end if; return case when p_class = 'conversation' then v_round end; end $$;
# 같은 통화를 다시 분류하면 차수가 또 늘어난다
create or replace function core.label_call(p_call_id uuid, p_class text, p_outcome text, p_source text) returns int language plpgsql as $$ declare v_lead uuid; v_round int; v_start timestamptz; begin if not app.is_system() then raise exception 'system' using errcode = '42501'; end if; if p_source is not null and p_source not in ('jev', 'llm', 'rule') then raise exception 'source' using errcode = '22023'; end if; select k.lead_id, k.round_no, k.started_at into v_lead, v_round, v_start from core.call k where k.tenant_id = app.tenant_id() and k.id = p_call_id for update; if not found then return null; end if; update core.call k set conversation_class = p_class, outcome = case when k.outcome_source = 'human' then k.outcome else p_outcome end, outcome_source = case when k.outcome_source = 'human' then k.outcome_source when p_outcome is null then null else p_source end where k.tenant_id = app.tenant_id() and k.id = p_call_id; if p_class = 'conversation' then update core.call set round_no = null where tenant_id = app.tenant_id() and id = p_call_id; update core.lead l set round_count = l.round_count + 1, status = case when l.status = 'assigned' then 'in_progress' else l.status end, first_call_at = coalesce(l.first_call_at, v_start) where l.tenant_id = app.tenant_id() and l.id = v_lead returning l.round_count into v_round; update core.call set round_no = v_round where tenant_id = app.tenant_id() and id = p_call_id; end if; return case when p_class = 'conversation' then v_round end; end $$;
# 등록한 프롬프트 글을 고칠 수 있게 한다(내용 해시는 계속 계산한다)
do $m$ declare d text; begin d := pg_get_functiondef('platform.prompt_version_guard()'::regprocedure); execute replace(d, $r$if tg_op = 'UPDATE' and$r$, $r$if false and$r$); end $m$;
# 판단 질문의 글을 고칠 수 있게 한다
drop trigger question_def_guard on platform.question_def;
# 판단 묶음의 모델을 바꿀 수 있게 한다
drop trigger question_set_guard on platform.question_set;
# 켠 판단 묶음의 구성원을 바꿀 수 있게 한다
drop trigger question_set_member_guard on platform.question_set_member;
# 업종 팩의 내용을 고칠 수 있게 한다
drop trigger industry_pack_guard on platform.industry_pack;
# 업종 팩 복사를 시스템 컨텍스트 밖에서도 부를 수 있게 한다
do $m$ declare d text; begin d := pg_get_functiondef('app.apply_industry_pack()'::regprocedure); execute replace(d, $r$if not app.is_system() then$r$, $r$if false then$r$); end $m$;
# 짚을 포인트의 화법을 플레이북 버전에서 찾지 않고 받은 키를 그대로 쓴다
do $m$ declare d text; begin d := pg_get_functiondef('ai.next_point_normalize()'::regprocedure); execute replace(d, $r$select jsonb_build_object('key', s ->> 'key', 'title', s ->> 'title') into v_track$r$, $r$v_track := jsonb_build_object('key', v_key, 'title', v_key); perform 1$r$); end $m$;
MUTATIONS

echo "mutations: $i, not caught: $missed"
[[ "$missed" -eq 0 ]]
