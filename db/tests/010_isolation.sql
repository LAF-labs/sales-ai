-- 010_isolation.sql
-- 고객사 격리와 열람 범위 테스트. 실패하면 예외로 멈춘다.
-- 고객사 A(영업사원 2명, 리더 1명)와 고객사 B를 만들고, 서로의 데이터가 어떤 경로로도 보이지 않는지 확인한다.

\set ON_ERROR_STOP on

-- 테스트용 로그인 역할
create role t_api     login in role app_rw;
create role t_chat    login in role app_analytics;
create role t_console login in role app_platform;

-- ---------------------------------------------------------------------------
-- 0. 스키마 규칙 검사
-- ---------------------------------------------------------------------------
do $$
declare n int; msg text;
begin
  select count(*), string_agg(problem, E'\n') into n, msg from app.check_tenant_invariants();
  if n > 0 then raise exception E'스키마 규칙 위반 % 건:\n%', n, msg; end if;
end $$;

-- ---------------------------------------------------------------------------
-- 준비: 슈퍼유저로 두 고객사의 데이터를 넣는다(슈퍼유저는 RLS를 받지 않는다).
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status) values
  ('a0000000-0000-0000-0000-000000000001', 'tenant-a', 'A사', 'active'),
  ('b0000000-0000-0000-0000-000000000001', 'tenant-b', 'B사', 'active');

insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000000a1', 'sub-a-rep1',   'A 영업1'),
  ('00000000-0000-0000-0000-0000000000a2', 'sub-a-rep2',   'A 영업2'),
  ('00000000-0000-0000-0000-0000000000a3', 'sub-a-leader', 'A 리더'),
  ('00000000-0000-0000-0000-0000000000b1', 'sub-b-rep1',   'B 영업1');

insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'rep',    'A 영업1'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a2', 'rep',    'A 영업2'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a3', 'leader', 'A 리더'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 'rep',    'B 영업1');

insert into core.product (tenant_id, id, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-00000000e001', '상품 A'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-00000000e001', '상품 B');

insert into core.lead_source (tenant_id, id, kind, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-00000000f001', 'meta_lead_ads', 'A 광고'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-00000000f001', 'meta_lead_ads', 'B 광고');

insert into core.follow_up_policy (tenant_id, id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000d1'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000d1');

insert into kb.concept (tenant_id, id, ctype, key, label) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000c1', 'objection', 'price_too_high', '가격 부담'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000c1', 'objection', 'price_too_high', '가격 부담');

insert into kb.playbook (tenant_id, id, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e1', 'A 기본'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000e1', 'B 기본');
insert into kb.playbook_version (tenant_id, id, playbook_id, version, sections, status, approved_by, approved_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e2', 'a0000000-0000-0000-0000-0000000000e1', 1, '[]', 'active', 'a0000000-0000-0000-0000-0000000000a3', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e3', 'a0000000-0000-0000-0000-0000000000e1', 2, '[]', 'draft',  null, null),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000e2', 'b0000000-0000-0000-0000-0000000000e1', 1, '[]', 'draft',  null, null);

insert into kb.proposal (tenant_id, id, ptype, title, rationale, change, evidence) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f1', 'add_lesson', 'A 개선안', '근거', '{}', '{}'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000f1', 'add_lesson', 'B 개선안', '근거', '{}', '{}');

insert into kb.lesson (tenant_id, id, statement, status, approved_by, approved_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f2', 'A 승인 교훈', 'approved', 'a0000000-0000-0000-0000-0000000000a3', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f3', 'A 가설 교훈', 'hypothesis', null, null),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000f2', 'B 승인 교훈', 'approved', 'b0000000-0000-0000-0000-0000000000b1', now());

insert into core.contact (tenant_id, id, name_enc, phone_enc, phone_bidx) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c01', '\x01', '\x01', '\x01'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c02', '\x02', '\x02', '\x02'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000c01', '\x03', '\x03', '\x03');

insert into core.lead (tenant_id, id, contact_id, source_id, product_id, status, assigned_membership_id, assigned_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000c01', 'a0000000-0000-0000-0000-00000000f001', 'a0000000-0000-0000-0000-00000000e001', 'assigned', 'a0000000-0000-0000-0000-0000000000a1', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000c02', 'a0000000-0000-0000-0000-00000000f001', 'a0000000-0000-0000-0000-00000000e001', 'assigned', 'a0000000-0000-0000-0000-0000000000a2', now()),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000c01', 'b0000000-0000-0000-0000-00000000f001', 'b0000000-0000-0000-0000-00000000e001', 'assigned', 'b0000000-0000-0000-0000-0000000000b1', now());

insert into core.lead_assignment (tenant_id, lead_id, membership_id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000a1'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000a2'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000b1');

insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, round_no) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000a1', now(), true, 1),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000a2', now(), true, 1),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000b1', now(), true, 1);

insert into core.recording_upload (tenant_id, call_id, lead_id, object_key, delete_after) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a/1', now() + interval '1 day'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a/2', now() + interval '1 day'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b/1', now() + interval '1 day');

insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000301', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', '\x01'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000302', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'x', 'x', 'r1', '\x02'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000301', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', '\x03');

insert into core.follow_up (tenant_id, lead_id, after_call_id, round_no) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000201', 2),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000202', 2),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000201', 2);

insert into core.rep_daily_stats (tenant_id, day, membership_id, call_attempts) values
  ('a0000000-0000-0000-0000-000000000001', current_date, 'a0000000-0000-0000-0000-0000000000a1', 5),
  ('a0000000-0000-0000-0000-000000000001', current_date, 'a0000000-0000-0000-0000-0000000000a2', 7),
  ('b0000000-0000-0000-0000-000000000001', current_date, 'b0000000-0000-0000-0000-0000000000b1', 9);

insert into core.audit_log (tenant_id, actor_kind, action) values
  ('a0000000-0000-0000-0000-000000000001', 'system', 'seed'),
  ('b0000000-0000-0000-0000-000000000001', 'system', 'seed');

insert into core.outbox_event (tenant_id, topic, payload) values
  ('a0000000-0000-0000-0000-000000000001', 'seed', '{}'),
  ('b0000000-0000-0000-0000-000000000001', 'seed', '{}');

insert into platform.ai_task (key, description, kind) values
  ('call.extract', '통화 분석', 'generate'), ('call.judge', '통화 판단', 'judge');
insert into platform.question_def (key, version, qtype, instructions, status) values
  ('call.outcome', 1, 'choice', 'What was the outcome of this sales call?', 'active');

insert into ai.run (tenant_id, task_key, provider, model, status) values
  ('a0000000-0000-0000-0000-000000000001', 'call.extract', 'anthropic', 'm', 'ok'),
  ('b0000000-0000-0000-0000-000000000001', 'call.extract', 'anthropic', 'm', 'ok');

insert into ai.call_analysis (tenant_id, call_id, lead_id, transcript_id, summary) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', 'A1 요약'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000302', 'A2 요약'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000301', 'B1 요약');

insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by) values
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"positive"', 'jev'),
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'call.outcome', 1, '"declined"', 'jev'),
  ('b0000000-0000-0000-0000-000000000001', 'call', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"positive"', 'jev');

insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000c1', 'a0000000-0000-0000-0000-000000000301', 'jev'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000c1', 'a0000000-0000-0000-0000-000000000302', 'jev'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000c1', 'b0000000-0000-0000-0000-000000000301', 'jev');

insert into platform.question_def (key, version, qtype, instructions, param_kind, status) values
  ('concept.objection', 1, 'noul', 'Did the customer express this concern: {description}?', 'concept', 'active');
insert into ai.label_pass (tenant_id, call_id, lead_id, transcript_id, question_key, question_version, model_version, results) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', 'concept.objection', 1, 'jev-test', '{"price_too_high": {"p": 0.97}, "no_time": {"p": 0.02}}'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000301', 'concept.objection', 1, 'jev-test', '{"price_too_high": {"p": 0.10}}');

insert into ai.brief (tenant_id, lead_id, round_no, kind, status) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 1, 'full', 'ready'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 1, 'full', 'ready'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 1, 'full', 'ready');

insert into ai.gold_label (tenant_id, question_key, subject_type, subject_id, label, source, split) values
  ('a0000000-0000-0000-0000-000000000001', 'call.outcome', 'call', 'a0000000-0000-0000-0000-000000000201', '"positive"', 'review', 'calibration'),
  ('b0000000-0000-0000-0000-000000000001', 'call.outcome', 'call', 'b0000000-0000-0000-0000-000000000201', '"positive"', 'review', 'calibration');

insert into ai.chat_session (tenant_id, id, membership_id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000401', 'a0000000-0000-0000-0000-0000000000a3'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000401', 'b0000000-0000-0000-0000-0000000000b1');

-- 검사 도우미: 모든 고객사 테이블에서 조건에 맞는 행 수의 합을 센다.
create or replace function pg_temp.count_where(cond text) returns bigint
language plpgsql as $$
declare t record; n bigint; total bigint := 0;
begin
  for t in
    select format('%I.%I', n.nspname, c.relname) as fq
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('core', 'ai', 'kb') and c.relkind in ('r', 'p') and not c.relispartition
  loop
    execute format('select count(*) from %s where %s', t.fq, cond) into n;
    total := total + n;
  end loop;
  return total;
end $$;
grant execute on function pg_temp.count_where(text) to public;

-- ---------------------------------------------------------------------------
-- 1. 컨텍스트가 없으면 아무것도 보이지 않는다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
do $$
begin
  if pg_temp.count_where('true') <> 0 then
    raise exception '컨텍스트 없이 행이 보임';
  end if;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 2. A사 리더: A사 데이터는 보이고 B사 데이터는 어느 테이블에서도 보이지 않는다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
set local app.membership_id = 'a0000000-0000-0000-0000-0000000000a3';
set local app.role = 'leader';
do $$
declare n bigint;
begin
  if pg_temp.count_where($c$tenant_id <> 'a0000000-0000-0000-0000-000000000001'$c$) <> 0 then
    raise exception 'A사 컨텍스트에서 다른 고객사의 행이 보임';
  end if;
  select count(*) into n from core.lead;
  if n <> 2 then raise exception 'A사 리더가 보는 문의 수가 2가 아님: %', n; end if;
  select count(*) into n from core.transcript;
  if n <> 2 then raise exception 'A사 리더가 보는 전사본 수가 2가 아님: %', n; end if;
  select count(*) into n from kb.proposal;
  if n <> 1 then raise exception 'A사 리더가 보는 개선안 수가 1이 아님: %', n; end if;
  select count(*) into n from platform.tenant;
  if n <> 1 then raise exception 'API 역할이 다른 고객사의 정보를 봄: %', n; end if;
end $$;

-- 다른 고객사 이름으로 쓰기 시도
do $$
begin
  begin
    insert into core.product (tenant_id, name) values ('b0000000-0000-0000-0000-000000000001', '침입');
    raise exception 'A사 컨텍스트에서 B사 행을 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    update core.lead set tenant_id = 'b0000000-0000-0000-0000-000000000001'
    where id = 'a0000000-0000-0000-0000-000000000101';
    raise exception 'A사 행의 고객사를 바꿀 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from intake.batch;
    raise exception 'API 역할이 반입 구역을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.user_account;
    raise exception 'API 역할이 계정 목록을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.inbound_event;
    raise exception 'API 역할이 수신 원본을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    update core.audit_log set action = 'x';
    raise exception '감사 기록을 고칠 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into core.transcript (tenant_id, call_id, lead_id, stt_provider, stt_model, redaction_version, version, is_current, body_enc)
    values ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201',
            'a0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', 2, false, '\x00');
    raise exception '워커가 아닌 역할이 전사본을 쓸 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;

-- 사용량은 현재 고객사에만 더해진다.
select platform.record_usage('stt_seconds', 60, 0.01);
do $$
begin
  -- 리더는 수신 경로를 등록할 수 없다(설정 권한 아님).
  begin
    perform platform.register_source_route('meta_leadgen', 'page1:form1', 'a0000000-0000-0000-0000-00000000f001');
    raise exception '설정 권한 없이 수신 경로를 등록함';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 수신 경로: 다른 고객사가 쓰는 식별자는 가져올 수 없다.
begin;
set local role t_api;
set local app.tenant_id = 'b0000000-0000-0000-0000-000000000001';
set local app.role = 'admin';
select platform.register_source_route('meta_leadgen', 'page9:form9', 'b0000000-0000-0000-0000-00000000f001');
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
do $$
begin
  begin
    perform platform.register_source_route('meta_leadgen', 'page9:form9', 'a0000000-0000-0000-0000-00000000f001');
    raise exception '다른 고객사의 수신 경로를 가져올 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 수신 경로: 다른 고객사의 유입 경로를 가리킬 수 없다.
begin;
set local role t_api;
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
set local app.role = 'admin';
do $$
begin
  begin
    perform platform.register_source_route('meta_leadgen', 'page7:form7', 'b0000000-0000-0000-0000-00000000f001');
    raise exception '수신 경로가 다른 고객사의 유입 경로를 가리킴';
  exception when foreign_key_violation then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 3. 복합 외래키: RLS를 우회하는 역할이라도 다른 고객사의 행을 가리킬 수 없다.
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    insert into core.call (tenant_id, lead_id, membership_id, started_at)
    values ('a0000000-0000-0000-0000-000000000001',
            'b0000000-0000-0000-0000-000000000101',     -- B사의 문의
            'a0000000-0000-0000-0000-0000000000a1', now());
    raise exception '다른 고객사의 문의를 가리키는 통화를 넣을 수 있음';
  exception when foreign_key_violation then null;
  end;
  begin
    insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source)
    values ('a0000000-0000-0000-0000-000000000001',
            'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101',
            'b0000000-0000-0000-0000-0000000000c1',     -- B사의 개념
            'a0000000-0000-0000-0000-000000000301',
            'llm');
    raise exception '다른 고객사의 개념을 가리키는 관찰을 넣을 수 있음';
  exception when foreign_key_violation then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 4. A사 영업사원 1: 본인 담당 문의와 그에 딸린 기록만 본다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
set local app.membership_id = 'a0000000-0000-0000-0000-0000000000a1';
set local app.role = 'rep';
do $$
declare n bigint; t text;
begin
  foreach t in array array[
    'core.lead', 'core.contact', 'core.call', 'core.recording_upload', 'core.transcript',
    'core.follow_up', 'core.lead_assignment', 'core.rep_daily_stats',
    'ai.call_analysis', 'ai.judgment', 'ai.observation', 'ai.brief']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 1 then raise exception '영업사원 1이 % 에서 보는 행 수가 1이 아님: %', t, n; end if;
  end loop;

  foreach t in array array['kb.proposal', 'kb.experiment', 'ai.run', 'ai.gold_label', 'ai.calibration',
                           'ai.label_pass', 'ai.chat_session', 'core.audit_log', 'core.outbox_event']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 0 then raise exception '영업사원이 % 를 볼 수 있음: %', t, n; end if;
  end loop;

  select count(*) into n from kb.lesson;
  if n <> 1 then raise exception '영업사원이 승인되지 않은 교훈을 봄: %', n; end if;
  select count(*) into n from kb.playbook_version;
  if n <> 1 then raise exception '영업사원이 활성이 아닌 플레이북 버전을 봄: %', n; end if;
  select count(*) into n from core.membership;
  if n <> 3 then raise exception '영업사원이 같은 고객사 구성원 목록을 못 봄: %', n; end if;

  -- 남의 문의는 고칠 수 없다(보이지 않으므로 0행).
  update core.lead set priority_score = 0.9 where id = 'a0000000-0000-0000-0000-000000000102';
  get diagnostics n = row_count;
  if n <> 0 then raise exception '영업사원이 남의 문의를 고침'; end if;

  -- 본인 문의는 고칠 수 있다.
  update core.lead set next_action_at = now() where id = 'a0000000-0000-0000-0000-000000000101';
  get diagnostics n = row_count;
  if n <> 1 then raise exception '영업사원이 본인 문의를 고치지 못함'; end if;

  -- 담당자를 바꿀 수는 없다.
  begin
    update core.lead set assigned_membership_id = 'a0000000-0000-0000-0000-0000000000a2'
    where id = 'a0000000-0000-0000-0000-000000000101';
    raise exception '영업사원이 담당자를 바꿀 수 있음';
  exception when insufficient_privilege then null;
  end;

  -- 설정과 지식은 바꿀 수 없다.
  begin
    insert into core.product (tenant_id, name) values ('a0000000-0000-0000-0000-000000000001', '임의 상품');
    raise exception '영업사원이 상품을 추가할 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into kb.lesson (tenant_id, statement, status, approved_by, approved_at)
    values ('a0000000-0000-0000-0000-000000000001', '임의 교훈', 'approved', 'a0000000-0000-0000-0000-0000000000a1', now());
    raise exception '영업사원이 교훈을 승인 상태로 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;

  -- 본인 통화의 결과를 사람 판단으로 고치는 것은 된다.
  insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by, is_current)
  values ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201',
          'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"undecided"', 'human', false);
  -- AI 판단인 척 넣는 것은 안 된다.
  begin
    insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by, is_current)
    values ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201',
            'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"purchased"', 'jev', false);
    raise exception '영업사원이 AI 판단을 직접 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 5. 설정 전용 운영자: 설정은 보고 고객 대화는 보지 못한다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
set local app.role = 'operator_config';
do $$
declare n bigint; t text;
begin
  select count(*) into n from core.lead_source;
  if n <> 1 then raise exception '설정 운영자가 유입 경로를 못 봄'; end if;
  foreach t in array array['core.lead', 'core.contact', 'core.call', 'core.transcript',
                           'ai.call_analysis', 'ai.brief', 'ai.judgment']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 0 then raise exception '설정 운영자가 % 를 볼 수 있음: %', t, n; end if;
  end loop;
  insert into core.product (tenant_id, name) values ('a0000000-0000-0000-0000-000000000001', '운영자가 넣은 상품');
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 6. 관리자 채팅용 역할: 뷰만 읽고, 뷰를 거쳐도 현재 고객사만 나오며, 컨텍스트를 바꿀 수 없다.
-- ---------------------------------------------------------------------------
begin;
set local role t_chat;
set local app.tenant_id = 'a0000000-0000-0000-0000-000000000001';
set local app.membership_id = 'a0000000-0000-0000-0000-0000000000a3';
set local app.role = 'leader';
do $$
declare n bigint;
begin
  select count(*) into n from analytics.lead_facts;
  if n <> 2 then raise exception '분석 뷰의 문의 수가 2가 아님: %', n; end if;
  select count(*) into n from analytics.call_facts;
  if n <> 2 then raise exception '분석 뷰의 통화 수가 2가 아님: %', n; end if;
  select count(*) into n from analytics.rep_daily;
  if n <> 2 then raise exception '분석 뷰의 성과 행 수가 2가 아님: %', n; end if;

  begin
    perform set_config('app.tenant_id', 'b0000000-0000-0000-0000-000000000001', true);
    raise exception '분석 역할이 컨텍스트를 바꿀 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from core.lead;
    raise exception '분석 역할이 기본 테이블을 직접 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.tenant;
    raise exception '분석 역할이 고객사 목록을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 컨텍스트가 없는 분석 역할은 뷰에서도 아무것도 보지 못한다.
begin;
set local role t_chat;
do $$
declare n bigint;
begin
  select count(*) into n from analytics.lead_facts;
  if n <> 0 then raise exception '컨텍스트 없는 분석 역할이 행을 봄: %', n; end if;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 7. 운영 콘솔 역할: 고객사 목록은 보지만 업무 데이터에는 권한이 없다.
-- ---------------------------------------------------------------------------
begin;
set local role t_console;
do $$
declare n bigint;
begin
  select count(*) into n from platform.tenant;
  if n <> 2 then raise exception '운영 콘솔이 고객사 목록을 못 봄: %', n; end if;
  begin
    perform 1 from core.lead;
    raise exception '운영 콘솔이 업무 데이터를 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 8. 사람의 확인이 필요한 상태는 사람 없이 될 수 없다.
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    update kb.proposal set status = 'approved' where id = 'a0000000-0000-0000-0000-0000000000f1';
    raise exception '검토자 없이 개선안이 승인됨';
  exception when check_violation then null;
  end;
  begin
    update core.follow_up set status = 'scheduled', scheduled_at = now()
    where lead_id = 'a0000000-0000-0000-0000-000000000101';
    raise exception '확정한 사람 없이 재통화 일정이 잡힘';
  exception when check_violation then null;
  end;
  begin
    update kb.playbook_version set status = 'active' where id = 'b0000000-0000-0000-0000-0000000000e2';
    raise exception '승인자 없이 플레이북 버전이 활성화됨';
  exception when check_violation then null;
  end;
end $$;

-- 틀 질문은 한 통화에 항목마다 판단을 하나씩 가진다. 같은 항목의 현재 판단은 하나뿐이다.
begin;
insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, param_key, answer, decided_by) values
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'price_too_high', 'true', 'jev'),
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'no_time', 'false', 'llm');
do $$
begin
  begin
    insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, param_key, answer, decided_by) values
      ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'price_too_high', 'false', 'llm');
    raise exception '같은 항목에 현재 판단이 둘 생김';
  exception when unique_violation then null;
  end;
end $$;
rollback;

-- 전사 본문은 있거나, 지운 시각이 있거나 둘 중 하나다.
do $$
begin
  begin
    update core.transcript set body_enc = null where id = 'a0000000-0000-0000-0000-000000000301';
    raise exception '지운 기록 없이 전사 본문이 비워짐';
  exception when check_violation then null;
  end;
  begin
    update core.transcript set body_purged_at = now() where id = 'a0000000-0000-0000-0000-000000000301';
    raise exception '본문이 남아 있는데 지웠다고 기록됨';
  exception when check_violation then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 9. 월별 분할 조각을 만들어도 규칙이 유지된다.
-- ---------------------------------------------------------------------------
set role app_owner;
-- 조각은 항상 미리 만든다(다음 달 것). 기본 조각에 그 달의 행이 이미 있으면 만들 수 없다.
call app.ensure_month_partition('ai.run', (current_date + interval '1 month')::date);
call app.ensure_month_partition('core.audit_log', (current_date + interval '1 month')::date);
reset role;
do $$
declare n int; msg text;
begin
  select count(*), string_agg(problem, E'\n') into n, msg from app.check_tenant_invariants();
  if n > 0 then raise exception E'분할 조각 생성 뒤 규칙 위반 % 건:\n%', n, msg; end if;
end $$;

-- 구성원 목록 동기화 확인
do $$
declare n int;
begin
  select count(*) into n from platform.user_tenant;
  if n <> 4 then raise exception 'user_tenant 동기화 실패: %', n; end if;
end $$;
