-- 020_ontology_stats.sql
-- 관계 통계(kb.refresh_relation_stats)와 쉬는 개념 전환(kb.refresh_concept_status)의 규칙 테스트.
-- 07 문서 3장의 예를 그대로 만든다: 고객사 성사 12%, '가격' 반론 문의 300건 중 18건 성사, 화법 3건 중 0건.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.industry_pack (key, version, title, content, status) values
  ('test-pack', 1, '시험 업종', '{"priors": {"won_rate": 0.10}}', 'active');
insert into platform.tenant (id, slug, name, status, industry_pack_key) values
  ('c0000000-0000-0000-0000-000000000001', 'tenant-c', 'C사', 'active', 'test-pack');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000000c1', 'sub-c-rep', 'C 영업');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000c1', 'rep', 'C 영업');

insert into kb.concept (tenant_id, id, ctype, key, label, leaks_outcome, status, status_changed_at) values
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c1', 'objection',  'price',         '가격',     false, 'active',  now()),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c2', 'talk_track', 'value_reframe', '가치 환기', false, 'active',  now()),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c3', 'topic',      'payment_guide', '결제 안내', true,  'active',  now()),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c4', 'topic',      'old_topic',     '옛 주제',   false, 'active',  '2026-09-01'),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c5', 'need',       'revived',       '되살아남', false, 'dormant', '2026-11-01'),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000c6', 'need',       'timing',        '시기',     false, 'active',  now());

-- 문의 1~1000: 1~120 성사, 121~1000 실패(모두 종결). 1001~1050: 진행 중.
-- 번호 i의 문의와 연락처 id는 끝 12자리가 i다.
insert into core.contact (tenant_id, id)
select 'c0000000-0000-0000-0000-000000000001', ('c0000000-0000-0000-0001-' || lpad(i::text, 12, '0'))::uuid
from generate_series(1, 1050) i;

insert into core.lead (tenant_id, id, contact_id, received_at, status, assigned_membership_id, assigned_at, closed_at)
select 'c0000000-0000-0000-0000-000000000001',
       ('c0000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid,
       ('c0000000-0000-0000-0001-' || lpad(i::text, 12, '0'))::uuid,
       timestamptz '2026-10-01 10:00+09' + make_interval(mins => i),
       case when i <= 120 then 'won' when i <= 1000 then 'lost' else 'in_progress' end,
       'c0000000-0000-0000-0000-0000000000a1', timestamptz '2026-10-01 10:00+09',
       case when i <= 1000 then timestamptz '2026-11-01 10:00+09' end
from generate_series(1, 1050) i;

-- 문의마다 대화 한 번(접수 하루 뒤).
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, conversation_class)
select 'c0000000-0000-0000-0000-000000000001',
       ('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid,
       ('c0000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid,
       'c0000000-0000-0000-0000-0000000000a1',
       timestamptz '2026-10-02 10:00+09' + make_interval(mins => i), true, 'conversation'
from generate_series(1, 1050) i;

-- 문의 110: 같은 개념이 나온 통화가 두 번 더 있다(문의 단위로 한 번만 세는지 본다).
-- 문의 350: 개념보다 먼저(접수 한 시간 뒤, 짧은 통화) 화법을 썼다(맥락 뒤의 화법만 세는지 본다).
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, conversation_class) values
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0004-000000000001', 'c0000000-0000-0000-0002-000000000110', 'c0000000-0000-0000-0000-0000000000a1', '2026-10-05 10:00+09', true, 'conversation'),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0004-000000000002', 'c0000000-0000-0000-0002-000000000110', 'c0000000-0000-0000-0000-0000000000a1', '2026-10-06 10:00+09', true, 'conversation'),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0004-000000000003', 'c0000000-0000-0000-0002-000000000350', 'c0000000-0000-0000-0000-0000000000a1', '2026-10-01 11:00+09', true, 'brief'),
  ('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0004-000000000004', 'c0000000-0000-0000-0002-000000001001', 'c0000000-0000-0000-0000-0000000000a1', '2026-11-20 11:00+09', true, 'conversation');

insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count)
select k.tenant_id, ('c0000000-0000-0000-0005-' || right(k.id::text, 12))::uuid, k.id, k.lead_id, 'x', 'x', 'r1', '\x00', 10
from core.call k where k.tenant_id = 'c0000000-0000-0000-0000-000000000001' and k.id::text like 'c0000000-0000-0000-0003-%';
insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count)
select k.tenant_id, ('c0000000-0000-0000-0006-' || right(k.id::text, 12))::uuid, k.id, k.lead_id, 'x', 'x', 'r1', '\x00', 10
from core.call k where k.tenant_id = 'c0000000-0000-0000-0000-000000000001' and k.id::text like 'c0000000-0000-0000-0004-%';

-- 관찰을 넣는 도우미(슈퍼유저로 바로 넣는다).
create or replace function pg_temp.observe(p_call uuid, p_concept uuid, p_conf real default null) returns void
language sql as $$
  -- 관찰은 통화 10분 뒤에 생긴 것으로 둔다(통계는 as_of 전에 생긴 관찰만 읽는다).
  insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source, evidence, confidence, created_at)
  select k.tenant_id, k.id, k.lead_id, p_concept, t.id, 'llm', '[{"from_seq": 0, "to_seq": 1}]', p_conf,
         k.started_at + interval '10 minutes'
  from core.call k join core.transcript t on t.tenant_id = k.tenant_id and t.call_id = k.id
  where k.id = p_call
$$;

-- '가격'은 문의 103~402(성사 18건: 103~120)와 진행 중 문의 1001~1050에서 나온다.
select pg_temp.observe(('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, 'c0000000-0000-0000-0000-0000000000c1')
from generate_series(103, 402) i;
select pg_temp.observe(('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, 'c0000000-0000-0000-0000-0000000000c1')
from generate_series(1001, 1050) i;
select pg_temp.observe('c0000000-0000-0000-0004-000000000001', 'c0000000-0000-0000-0000-0000000000c1');
select pg_temp.observe('c0000000-0000-0000-0004-000000000002', 'c0000000-0000-0000-0000-0000000000c1');
-- 화법은 문의 400~402에서 같은 통화에, 문의 350에서는 개념보다 앞선 통화에만 나온다.
select pg_temp.observe(('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, 'c0000000-0000-0000-0000-0000000000c2')
from generate_series(400, 402) i;
select pg_temp.observe('c0000000-0000-0000-0004-000000000003', 'c0000000-0000-0000-0000-0000000000c2');
-- 결과 뒤에만 나오는 개념은 성사 문의 전부에서 나온다.
select pg_temp.observe(('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, 'c0000000-0000-0000-0000-0000000000c3')
from generate_series(1, 120) i;
-- 애매한 관찰(확률 0.5)은 버리지 않고 가중치로 센다: 성사 문의 1~10에서 나온 '시기'.
select pg_temp.observe(('c0000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, 'c0000000-0000-0000-0000-0000000000c6', 0.5)
from generate_series(1, 10) i;
-- 쉬던 개념이 다시 나왔다.
select pg_temp.observe('c0000000-0000-0000-0004-000000000004', 'c0000000-0000-0000-0000-0000000000c5');

-- ---------------------------------------------------------------------------
-- 1. 시스템 작업만 계산한다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('c0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  begin
    perform kb.refresh_relation_stats('2026-12-01');
    raise exception '영업사원이 관계 통계를 계산함';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 2. 숫자: 문의 단위, 종결된 문의만, 맥락 기준선으로 당김.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('c0000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare
  n int;
  r record;
  t_rate double precision;
  c_rate double precision;
begin
  n := kb.refresh_relation_stats('2026-12-01');
  if n = 0 then raise exception '관계 통계가 만들어지지 않음'; end if;

  select * into r from kb.relation_stat
  where as_of = '2026-12-01' and metric = 'won' and context_concept_id is null;
  if not found then raise exception '관계 통계 행이 없음'; end if;
  if r.n_leads <> 1000 or r.s_eff <> 120 or r.n_eff <> 1000 then
    raise exception '고객사 기준선이 틀림(진행 중 문의를 빼야 함): % / %', r.s_eff, r.n_eff;
  end if;
  if r.prior_source <> 'pack' or abs(r.prior_rate - 0.10) > 1e-9 then
    raise exception '고객사 기준선의 초기값이 업종 팩 기본값이 아님: % %', r.prior_source, r.prior_rate;
  end if;
  t_rate := (120 + 20 * 0.10) / 1020.0;
  if abs(r.rate_shrunk - t_rate) > 1e-9 then raise exception '고객사 축소 값이 틀림: %', r.rate_shrunk; end if;

  select * into r from kb.relation_stat
  where as_of = '2026-12-01' and metric = 'won'
    and context_concept_id = 'c0000000-0000-0000-0000-0000000000c1' and subject_concept_id is null;
  if not found then raise exception '관계 통계 행이 없음'; end if;
  if r.n_leads <> 300 or r.s_eff <> 18 or r.n_eff <> 300 then
    raise exception '맥락 기준선이 틀림(문의 단위, 종결만): % / %', r.s_eff, r.n_eff;
  end if;
  c_rate := (18 + 20 * t_rate) / 320.0;
  if r.prior_source <> 'tenant' or abs(r.rate_shrunk - c_rate) > 1e-9 then
    raise exception '맥락이 고객사 기준선으로 당겨지지 않음: % %', r.prior_source, r.rate_shrunk;
  end if;

  select * into r from kb.relation_stat
  where as_of = '2026-12-01' and metric = 'won'
    and context_concept_id = 'c0000000-0000-0000-0000-0000000000c1'
    and subject_concept_id = 'c0000000-0000-0000-0000-0000000000c2';
  if not found then raise exception '관계 통계 행이 없음'; end if;
  if r.n_leads <> 3 or r.s_eff <> 0 or r.n_eff <> 3 then
    raise exception '맥락+화법 표본이 틀림(맥락 앞의 화법은 빼야 함): % / %', r.s_eff, r.n_eff;
  end if;
  if r.prior_source <> 'context' or abs(r.rate_shrunk - (20 * c_rate) / 23.0) > 1e-9 then
    raise exception '화법이 맥락 기준선으로 당겨지지 않음: % %', r.prior_source, r.rate_shrunk;
  end if;
  -- 07 문서의 예: 고객사 평균으로 당기면 10%대로 "통하는 화법"처럼 보이지만, 맥락으로 당기면 맥락 기준보다 낮다.
  if not (r.rate_shrunk < c_rate and r.rate_shrunk < 0.06) then
    raise exception '0/3 화법이 맥락 기준보다 낮게 읽히지 않음: %', r.rate_shrunk;
  end if;
  if abs(r.alpha - 20 * c_rate) > 1e-9 or abs(r.beta - (3 + 20 * (1 - c_rate))) > 1e-9 then
    raise exception '베타 분포 모수가 틀림: % %', r.alpha, r.beta;
  end if;

  select * into r from kb.relation_stat
  where as_of = '2026-12-01' and metric = 'won'
    and context_concept_id = 'c0000000-0000-0000-0000-0000000000c6' and subject_concept_id is null;
  if not found then raise exception '관계 통계 행이 없음'; end if;
  if r.n_leads <> 10 or abs(r.n_eff - 5) > 1e-6 or abs(r.s_eff - 5) > 1e-6 or abs(r.rate_raw - 1) > 1e-9 then
    raise exception '확률 가중치가 반영되지 않음: n=% n_eff=% s_eff=%', r.n_leads, r.n_eff, r.s_eff;
  end if;
  if abs(r.rate_shrunk - (5 + 20 * t_rate) / 25.0) > 1e-6 then
    raise exception '가중 표본의 축소 값이 틀림: %', r.rate_shrunk;
  end if;

  select count(*) into n from kb.relation_stat
  where context_concept_id = 'c0000000-0000-0000-0000-0000000000c3' or subject_concept_id = 'c0000000-0000-0000-0000-0000000000c3';
  if n <> 0 then raise exception '결과 뒤에만 나오는 개념이 통계에 들어감'; end if;

  select * into r from kb.relation_stat
  where as_of = '2026-12-01' and metric = 'advanced' and context_concept_id is null;
  if not found then raise exception '관계 통계 행이 없음'; end if;
  -- 종결 1000건 + 다음 대화가 있었던 진행 중 문의 1건(1001). 성공은 성사 120건 + 그 1건.
  if r.n_leads <> 1001 or r.s_eff <> 121 or r.n_eff <> 1001 then
    raise exception 'advanced 기준선이 틀림: % / %', r.s_eff, r.n_eff;
  end if;
end $$;

-- 같은 날을 다시 계산하면 같은 결과다(덧셈 갱신이 아니다).
create temp table stat_before as
select metric, context_concept_id, subject_concept_id, n_leads, n_eff, s_eff, rate_raw, prior_rate, prior_source, m, rate_shrunk, alpha, beta
from kb.relation_stat where as_of = '2026-12-01';
do $$
declare n int;
begin
  perform kb.refresh_relation_stats('2026-12-01');
  select count(*) into n from (
    (select metric, context_concept_id, subject_concept_id, n_leads, n_eff, s_eff, rate_raw, prior_rate, prior_source, m, rate_shrunk, alpha, beta
     from kb.relation_stat where as_of = '2026-12-01'
     except select * from stat_before)
    union all
    (select * from stat_before
     except select metric, context_concept_id, subject_concept_id, n_leads, n_eff, s_eff, rate_raw, prior_rate, prior_source, m, rate_shrunk, alpha, beta
     from kb.relation_stat where as_of = '2026-12-01')) d;
  if n <> 0 then raise exception '다시 계산한 관계 통계가 다름: %행', n; end if;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 3. 쉬는 개념: 8주 동안 관찰이 없으면 dormant, 다시 나오면 active.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('c0000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare s_old text; s_rev text; s_price text;
begin
  perform kb.refresh_concept_status('2026-12-01');
  select status into s_old   from kb.concept where id = 'c0000000-0000-0000-0000-0000000000c4';
  select status into s_rev   from kb.concept where id = 'c0000000-0000-0000-0000-0000000000c5';
  select status into s_price from kb.concept where id = 'c0000000-0000-0000-0000-0000000000c1';
  if s_old <> 'dormant' then raise exception '관찰 없는 개념이 쉬는 상태가 되지 않음: %', s_old; end if;
  if s_rev <> 'active' then raise exception '다시 나온 개념이 되살아나지 않음: %', s_rev; end if;
  if s_price <> 'active' then raise exception '관찰이 있는 개념이 쉬게 됨: %', s_price; end if;
end $$;
rollback;
