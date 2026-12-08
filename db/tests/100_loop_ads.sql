-- 100_loop_ads.sql
-- 주간 개선 후보(두 비율 검정, BH, 영업사원별 방향, 상한)와 광고 피드백 사건(한 번만, 최적화 단계).

\set ON_ERROR_STOP on
\ir lib/context.psql

-- ---------------------------------------------------------------------------
-- 0. 정규 분포
-- ---------------------------------------------------------------------------
do $$
begin
  if abs(kb.norm_cdf(0) - 0.5) > 1e-7 or abs(kb.norm_cdf(1.959964) - 0.975) > 1e-6 or abs(kb.norm_cdf(-1) - 0.158655) > 1e-6 then
    raise exception '정규 누적분포가 틀림: % % %', kb.norm_cdf(0), kb.norm_cdf(1.959964), kb.norm_cdf(-1);
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1. 개선 후보. 문의 120건, 영업사원 2명(홀수 문의는 1, 짝수 문의는 2). 모두 가격 반론(맥락)이 나왔다.
--    i % 4 in (1, 2)  두 영업사원이 각 30건씩 "다시 보기" 화법을 썼다. 성사 60%
--    i % 4 = 3        영업사원 1만 "할인" 화법을 썼다. 성사 40%
--    i % 4 = 0        영업사원 2, 화법 없음. 성사 20%
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status) values
  ('f6000000-0000-0000-0000-000000000001', 'tenant-loop', '루프 시험', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000006a1', 'sub-loop-1', '루프 영업1'),
  ('00000000-0000-0000-0000-0000000006a2', 'sub-loop-2', '루프 영업2');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000006a1', 'rep', '영업1'),
  ('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000006a2', 'rep', '영업2');
insert into kb.concept (tenant_id, id, ctype, key, label) values
  ('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000c1', 'objection',  'price_high', '가격 부담'),
  ('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000c2', 'talk_track', 'reframe',    '다시 보기'),
  ('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000c3', 'talk_track', 'discount',   '할인');

create temp table loop_plan as
select i, case when i % 2 = 1 then 'f6000000-0000-0000-0000-0000000000a1' else 'f6000000-0000-0000-0000-0000000000a2' end::uuid as rep,
       case when i % 4 in (1, 2) then 'reframe' when i % 4 = 3 then 'discount' end as track,
       case when i % 4 in (1, 2) then (i / 4) % 5 < 3 when i % 4 = 3 then (i / 4) % 5 < 2 else (i / 4) % 5 = 0 end as won
from generate_series(1, 120) i;

insert into core.contact (tenant_id, id)
select 'f6000000-0000-0000-0000-000000000001', ('f6000000-0000-0000-0001-' || lpad(i::text, 12, '0'))::uuid from loop_plan;
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at, received_at, closed_at, round_count)
select 'f6000000-0000-0000-0000-000000000001', ('f6000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid,
       ('f6000000-0000-0000-0001-' || lpad(i::text, 12, '0'))::uuid, case when won then 'won' else 'lost' end, rep,
       '2026-10-01 10:00+09', '2026-10-01 10:00+09', '2026-11-01 10:00+09', 1
from loop_plan;
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, conversation_class)
select 'f6000000-0000-0000-0000-000000000001', ('f6000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid,
       ('f6000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid, rep,
       timestamptz '2026-10-02 10:00+09' + make_interval(mins => i), true, 'conversation'
from loop_plan;
insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count)
select 'f6000000-0000-0000-0000-000000000001', ('f6000000-0000-0000-0004-' || lpad(i::text, 12, '0'))::uuid,
       ('f6000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid, ('f6000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid,
       'x', 'x', 'r1', '\x00', 10
from loop_plan;
insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source, evidence, created_at)
select 'f6000000-0000-0000-0000-000000000001', ('f6000000-0000-0000-0003-' || lpad(p.i::text, 12, '0'))::uuid,
       ('f6000000-0000-0000-0002-' || lpad(p.i::text, 12, '0'))::uuid, c.id,
       ('f6000000-0000-0000-0004-' || lpad(p.i::text, 12, '0'))::uuid, 'llm', '[{"from_seq": 0, "to_seq": 1}]', '2026-10-03'
from loop_plan p
join kb.concept c on c.tenant_id = 'f6000000-0000-0000-0000-000000000001' and (c.key = 'price_high' or c.key = p.track);

set role t_api;
begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  begin
    perform kb.refresh_loop_candidates('2026-12-07');
    raise exception '영업사원이 개선 후보를 만듦';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000001', null, 'system');
select kb.refresh_relation_stats('2026-12-07');
select kb.refresh_loop_candidates('2026-12-07');
do $$
declare
  r record;
  d record;
begin
  select l.* into r from kb.loop_candidate l join kb.concept c on c.id = l.subject_concept_id
  where c.key = 'reframe' and l.metric = 'won';
  if not found then raise exception '다시 보기 후보가 없음'; end if;
  -- 쓴 문의 60건 성사 60%, 같은 맥락에서 안 쓴 60건 성사 30%
  if abs(r.rate - 0.6) > 1e-9 or abs(r.baseline_rate - 0.3) > 1e-9 or r.n_eff <> 60 or r.baseline_n_eff <> 60 then
    raise exception '비교 비율이 틀림: % % % %', r.rate, r.baseline_rate, r.n_eff, r.baseline_n_eff;
  end if;
  if r.p_value > 0.01 or not r.bh_pass then raise exception '뚜렷한 차이가 BH를 통과하지 못함: %', r.p_value; end if;
  -- 같은 효과의 advanced 지표 후보와 함께 1, 2위가 된다.
  if r.reps_with_sample <> 2 or r.reps_agree <> 2 or not r.rep_pass or not r.selected or r.select_rank > 2 then
    raise exception '영업사원별 방향 또는 선택이 틀림: % % % %', r.reps_with_sample, r.reps_agree, r.rep_pass, r.selected;
  end if;

  select l.* into d from kb.loop_candidate l join kb.concept c on c.id = l.subject_concept_id
  where c.key = 'discount' and l.metric = 'won';
  if not found then raise exception '할인 후보가 없음'; end if;
  -- 한 영업사원만 쓴 화법은 그 사람의 효과와 구분할 수 없으므로 올리지 않는다.
  if d.reps_with_sample <> 1 or d.rep_pass or d.selected then
    raise exception '한 사람만 쓴 화법이 선택됨: % % %', d.reps_with_sample, d.rep_pass, d.selected;
  end if;
end $$;
commit;

-- 상한: 주 1건으로 줄이면 하나만 남는다.
reset role;
update platform.tenant set settings = '{"loop": {"weekly_cap": 1}}' where id = 'f6000000-0000-0000-0000-000000000001';
set role t_api;
begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000001', null, 'system');
select kb.refresh_loop_candidates('2026-12-07');
do $$
begin
  if (select count(*) from kb.loop_candidate where selected) <> 1 then
    raise exception '주간 상한이 지켜지지 않음';
  end if;
end $$;
commit;
begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000001', 'f6000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  if (select count(*) from kb.loop_candidate) <> 0 then raise exception '영업사원이 개선 후보를 봄'; end if;
end $$;
commit;
reset role;

-- ---------------------------------------------------------------------------
-- 2. 광고 피드백 사건. 매체 리드 100건(2026-09-15부터 한 시간 간격 접수).
--    1~60 연결, 1~30 대화 성립, 1~10 2차 대화, 1~3 성사(접수 20일 뒤), 4 성사(접수 40일 뒤, 28일 밖).
--    리드 id가 형식에 맞지 않는 문의와 매체가 아닌 유입은 사건이 없다.
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status) values
  ('f6000000-0000-0000-0000-000000000002', 'tenant-ads', '광고 시험', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000006b1', 'sub-ads-rep', '광고 영업'),
  ('00000000-0000-0000-0000-0000000006b2', 'sub-ads-admin', '광고 관리자');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000006b1', 'rep', '광고 영업'),
  ('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0000-0000000000b2', '00000000-0000-0000-0000-0000000006b2', 'admin', '광고 관리자');
insert into core.lead_source (tenant_id, id, kind, name) values
  ('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0007-000000000001', 'meta_lead_ads', '광고 양식'),
  ('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0007-000000000002', 'web_form', '홈페이지');
insert into core.contact (tenant_id, id)
select 'f6000000-0000-0000-0000-000000000002', ('f6000000-0000-0000-0011-' || lpad(i::text, 12, '0'))::uuid from generate_series(1, 102) i;
insert into core.lead (tenant_id, id, contact_id, source_id, external_id, status, assigned_membership_id, assigned_at,
                       received_at, closed_at)
select 'f6000000-0000-0000-0000-000000000002', ('f6000000-0000-0000-0012-' || lpad(i::text, 12, '0'))::uuid,
       ('f6000000-0000-0000-0011-' || lpad(i::text, 12, '0'))::uuid,
       case when i = 102 then 'f6000000-0000-0000-0007-000000000002' else 'f6000000-0000-0000-0007-000000000001' end::uuid,
       case when i = 101 then 'not-a-lead-id' else '1000000000000' || lpad(i::text, 3, '0') end,
       case when i <= 4 then 'won' else 'in_progress' end, 'f6000000-0000-0000-0000-0000000000b1',
       r.at, r.at,
       case when i <= 3 then r.at + interval '20 days' when i = 4 then r.at + interval '40 days' end
from generate_series(1, 102) i
cross join lateral (select timestamptz '2026-09-15 09:00+09' + make_interval(hours => i) as at) r;
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected, conversation_class, round_no)
select 'f6000000-0000-0000-0000-000000000002', ('f6000000-0000-0000-0012-' || lpad(i::text, 12, '0'))::uuid,
       'f6000000-0000-0000-0000-0000000000b1', timestamptz '2026-09-16 10:00+09' + make_interval(hours => i), true,
       case when i <= 30 then 'conversation' else 'brief' end, case when i <= 30 then 1 end
from generate_series(1, 60) i;
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected, conversation_class, round_no)
select 'f6000000-0000-0000-0000-000000000002', ('f6000000-0000-0000-0012-' || lpad(i::text, 12, '0'))::uuid,
       'f6000000-0000-0000-0000-0000000000b1', timestamptz '2026-09-20 10:00+09' + make_interval(hours => i), true,
       'conversation', 2
from generate_series(1, 10) i;
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected, conversation_class)
select 'f6000000-0000-0000-0000-000000000002', ('f6000000-0000-0000-0012-' || lpad(i::text, 12, '0'))::uuid,
       'f6000000-0000-0000-0000-0000000000b1', '2026-09-20 10:00+09', true, 'conversation'
from generate_series(101, 102) i;

set role t_api;
begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000002', null, 'system');
do $$
declare
  n int;
  r record;
begin
  n := core.refresh_ad_feedback_events('2026-12-08 00:00+09');
  if n <> 204 then raise exception '사건 수가 틀림: %', n; end if;
  if core.refresh_ad_feedback_events('2026-12-08 00:00+09') <> 0 then raise exception '같은 사건을 또 만듦'; end if;
  if exists (select 1 from core.ad_feedback_event e join core.lead l on l.id = e.lead_id where l.external_id !~ '^[0-9]+$'
                                                                                    or l.source_id <> 'f6000000-0000-0000-0007-000000000001') then
    raise exception '매체 리드가 아닌 문의에 사건이 생김';
  end if;
  select * into r from core.ad_optimization_stage('2026-12-08');
  if r.stage is distinct from 'won' or abs(r.reach_rate - 0.03) > 1e-9 or r.n_leads <> 100 then
    raise exception '최적화 단계가 틀림: % % %', r.stage, r.reach_rate, r.n_leads;
  end if;
  -- 성사가 28일 안에 하나도 없으면 다음으로 깊은 단계(2차 대화 10%)
  delete from core.ad_feedback_event where stage = 'won';
  select * into r from core.ad_optimization_stage('2026-12-08');
  if r.stage is distinct from 'in_progress' or abs(r.reach_rate - 0.10) > 1e-9 then
    raise exception '성사 없는 최적화 단계가 틀림: % %', r.stage, r.reach_rate;
  end if;
  perform core.mark_ad_feedback_sent((select id from core.ad_feedback_event where stage = 'received' order by occurred_at limit 1),
                                     true, '200');
  if (select count(*) from core.ad_feedback_event where status = 'sent' and sent_at is not null and response_code = '200') <> 1 then
    raise exception '전송 기록이 틀림';
  end if;
  begin
    perform core.mark_ad_feedback_sent((select id from core.ad_feedback_event where status = 'pending' limit 1),
                                       false, 'error: customer name 홍길동');
    raise exception '응답 코드 칸에 본문이 들어감';
  exception when check_violation then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0000-0000000000b1', 'rep');
do $$
begin
  if (select count(*) from core.ad_feedback_event) <> 0 then raise exception '영업사원이 광고 사건을 봄'; end if;
end $$;
commit;
begin;
select pg_temp.enter('f6000000-0000-0000-0000-000000000002', 'f6000000-0000-0000-0000-0000000000b2', 'admin');
do $$
begin
  if (select count(*) from core.ad_feedback_event) = 0 then raise exception '관리자가 광고 사건을 못 봄'; end if;
end $$;
commit;
reset role;
