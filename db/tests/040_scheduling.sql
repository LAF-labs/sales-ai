-- 040_scheduling.sql
-- 다음 통화 시점: 슬롯 풀이(core.resolve_slot), 재통화 후보(core.follow_up_candidates), 오늘의 통화 목록(core.rep_worklist).
-- 기준 시각은 2026-12-08(화) 14:00, 서울. 통화 가능 시간은 평일 09:00~20:00, 최소 간격 2시간, 최대 30일.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.holiday (country, day, name) values
  ('KR', '2026-12-25', '성탄절'),
  ('KR', '2027-01-01', '새해 첫날')
on conflict do nothing;

-- 슬롯 하나를 풀어 기대값과 비교한다. 표시는 순서와 무관하게 비교한다.
create or replace function pg_temp.expect_slot(p_name text, p_slot jsonb, p_from text, p_to text, p_flags text[])
returns void
language plpgsql as $$
declare
  r record;
  v_flags text[];
  v_want  text[];
begin
  select * into r from core.resolve_slot(p_slot, timestamptz '2026-12-08 14:00+09', 'Asia/Seoul',
                                         '{"start": "09:00", "end": "20:00", "days": [1, 2, 3, 4, 5]}',
                                         interval '2 hours', interval '30 days', 'KR');
  v_flags := (select coalesce(array_agg(x order by x), '{}') from unnest(r.flags) x);
  v_want  := (select coalesce(array_agg(x order by x), '{}') from unnest(p_flags) x);
  if r.window_from is distinct from p_from::timestamptz or r.window_to is distinct from p_to::timestamptz
     or v_flags is distinct from v_want then
    raise exception '슬롯 풀이가 틀림(%): [%, %) % / 기대 [%, %) %',
      p_name, r.window_from at time zone 'Asia/Seoul', r.window_to at time zone 'Asia/Seoul', v_flags,
      p_from, p_to, v_want;
  end if;
end $$;

select pg_temp.expect_slot('이번 주 목요일 오후 3시쯤',
  '{"day": {"kind": "weekday", "weekday": 4, "week": "this"}, "part": "afternoon", "time": {"hour": 3, "minute": 0}, "approx": true}',
  '2026-12-10 14:45+09', '2026-12-10 15:45+09', '{}');
select pg_temp.expect_slot('이번 주 월요일(지남)',
  '{"day": {"kind": "weekday", "weekday": 1, "week": "this"}, "part": "any", "time": null, "approx": false}',
  '2026-12-14 09:00+09', '2026-12-14 20:00+09', '{rolled_next_week}');
select pg_temp.expect_slot('화요일에(오늘이 화요일)',
  '{"day": {"kind": "weekday", "weekday": 2, "week": "unspecified"}, "part": "any", "time": null, "approx": false}',
  '2026-12-15 09:00+09', '2026-12-15 20:00+09', '{}');
select pg_temp.expect_slot('다음 주 수요일 오전',
  '{"day": {"kind": "weekday", "weekday": 3, "week": "next"}, "part": "morning", "time": null, "approx": false}',
  '2026-12-16 09:00+09', '2026-12-16 12:00+09', '{}');
select pg_temp.expect_slot('3시에(오전 오후 없이)',
  '{"day": {"kind": "none"}, "part": "any", "time": {"hour": 3, "minute": 0}, "approx": false}',
  '2026-12-08 15:00+09', '2026-12-08 15:30+09', '{ampm_assumed,day_assumed,before_min_gap}');
select pg_temp.expect_slot('두 시간 뒤',
  '{"day": {"kind": "relative", "amount": 2, "unit": "hour"}, "part": "any", "time": null, "approx": false}',
  '2026-12-08 16:00+09', '2026-12-08 16:30+09', '{}');
select pg_temp.expect_slot('30분 뒤',
  '{"day": {"kind": "relative", "amount": 30, "unit": "minute"}, "part": "any", "time": null, "approx": false}',
  '2026-12-08 14:30+09', '2026-12-08 15:00+09', '{before_min_gap}');
select pg_temp.expect_slot('두 달 뒤',
  '{"day": {"kind": "relative", "amount": 2, "unit": "month"}, "part": "any", "time": null, "approx": true}',
  '2027-02-08 09:00+09', '2027-02-08 20:00+09', '{beyond_max_gap}');
select pg_temp.expect_slot('오늘 오후(이미 시작)',
  '{"day": {"kind": "relative", "amount": 0, "unit": "day"}, "part": "afternoon", "time": null, "approx": true}',
  '2026-12-08 14:00+09', '2026-12-08 18:00+09', '{before_min_gap}');
select pg_temp.expect_slot('5일에(이번 달 5일은 지남)',
  '{"day": {"kind": "date", "month": null, "day": 5}, "part": "any", "time": null, "approx": false}',
  '2027-01-05 09:00+09', '2027-01-05 20:00+09', '{}');
select pg_temp.expect_slot('2월 30일',
  '{"day": {"kind": "date", "month": 2, "day": 30}, "part": "any", "time": null, "approx": false}',
  null, null, '{invalid}');
select pg_temp.expect_slot('1월 1일(내년, 공휴일)',
  '{"day": {"kind": "date", "month": 1, "day": 1}, "part": "any", "time": null, "approx": false}',
  '2027-01-01 09:00+09', '2027-01-01 20:00+09', '{rolled_year,holiday,outside_call_hours}');
select pg_temp.expect_slot('25일(성탄절)',
  '{"day": {"kind": "date", "month": 12, "day": 25}, "part": "afternoon", "time": null, "approx": false}',
  '2026-12-25 13:30+09', '2026-12-25 18:00+09', '{holiday,outside_call_hours}');
select pg_temp.expect_slot('주말에',
  '{"day": {"kind": "period", "period": "weekend"}, "part": "any", "time": null, "approx": true}',
  '2026-12-12 09:00+09', '2026-12-13 20:00+09', '{outside_call_hours}');
select pg_temp.expect_slot('다음 주 오후',
  '{"day": {"kind": "period", "period": "next_week"}, "part": "afternoon", "time": null, "approx": true}',
  '2026-12-14 13:30+09', '2026-12-20 18:00+09', '{}');
select pg_temp.expect_slot('월말에',
  '{"day": {"kind": "period", "period": "month_end"}, "part": "any", "time": null, "approx": true}',
  '2026-12-21 09:00+09', '2026-12-31 20:00+09', '{}');
select pg_temp.expect_slot('10시에(오늘 10시는 지남)',
  '{"day": {"kind": "none"}, "part": "morning", "time": {"hour": 10, "minute": 0}, "approx": false}',
  '2026-12-09 10:00+09', '2026-12-09 10:30+09', '{day_assumed}');
select pg_temp.expect_slot('말이 없음',
  '{"day": {"kind": "none"}, "part": "any", "time": null, "approx": false}',
  null, null, '{no_request}');
select pg_temp.expect_slot('형식 오류(요일 9)',
  '{"day": {"kind": "weekday", "weekday": 9, "week": "this"}, "part": "any", "time": null, "approx": false}',
  null, null, '{invalid}');
select pg_temp.expect_slot('형식 오류(모르는 칸)',
  '{"day": {"kind": "none"}, "part": "any", "time": null, "approx": false, "date": "2026-12-10"}',
  null, null, '{invalid}');

-- 같은 입력이면 같은 결과다(시계를 읽지 않는다).
do $$
begin
  if (select row(r.*)::text from core.resolve_slot('{"day": {"kind": "period", "period": "weekend"}, "part": "any", "time": null, "approx": true}',
        '2026-12-08 14:00+09', 'Asia/Seoul', '{}', '2 hours', '30 days') r)
     is distinct from
     (select row(r.*)::text from core.resolve_slot('{"day": {"kind": "period", "period": "weekend"}, "part": "any", "time": null, "approx": true}',
        '2026-12-08 14:00+09', 'Asia/Seoul', '{}', '2 hours', '30 days') r) then
    raise exception '같은 입력에 다른 결과';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 재통화 후보와 오늘의 통화 목록
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status) values
  ('e0000000-0000-0000-0000-000000000001', 'tenant-e', 'E사', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000000e1', 'sub-e-rep1', 'E 영업1'),
  ('00000000-0000-0000-0000-0000000000e2', 'sub-e-rep2', 'E 영업2');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000e1', 'rep', 'E 영업1'),
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000e2', 'rep', 'E 영업2');
insert into core.follow_up_policy (tenant_id, id, max_rounds) values
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-0000000000d1', 3);

insert into core.contact (tenant_id, id, do_not_call, dnc_at)
select 'e0000000-0000-0000-0000-000000000001', ('e0000000-0000-0000-0001-' || lpad(i::text, 12, '0'))::uuid,
       i = 7, case when i = 7 then now() end
from generate_series(1, 12) i;

-- 문의 i(연락처 i). 접수 시각, 상태, 담당, 차수, 우선순위를 칸마다 정한다.
insert into core.lead (tenant_id, id, contact_id, received_at, status, assigned_membership_id, assigned_at, first_call_at,
                       round_count, priority_score, closed_at)
select 'e0000000-0000-0000-0000-000000000001',
       ('e0000000-0000-0000-0002-' || lpad(v.i::text, 12, '0'))::uuid,
       ('e0000000-0000-0000-0001-' || lpad(v.i::text, 12, '0'))::uuid,
       v.received::timestamptz, v.status, v.rep::uuid, v.received::timestamptz, v.first_call::timestamptz,
       v.rounds, v.prio, case when v.status in ('won', 'lost') then timestamptz '2026-12-08 12:00+09' end
from (values
  (1,  '2026-12-01 10:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-01 10:05+09', 1, 0.2::real),
  (2,  '2026-12-01 11:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-01 11:05+09', 1, 0.8),
  (3,  '2026-12-08 13:58+09', 'assigned',    'e0000000-0000-0000-0000-0000000000a1', null,                  0, null),
  (4,  '2026-12-08 13:50+09', 'assigned',    'e0000000-0000-0000-0000-0000000000a1', null,                  0, null),
  (5,  '2026-12-02 10:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-02 10:05+09', 1, 0.99),
  (6,  '2026-12-03 10:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-03 10:05+09', 1, 0.9),
  (7,  '2026-12-03 11:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-03 11:05+09', 1, 0.95),
  (8,  '2026-12-03 12:00+09', 'won',         'e0000000-0000-0000-0000-0000000000a1', '2026-12-03 12:05+09', 2, 0.97),
  (9,  '2026-12-08 13:59+09', 'assigned',    'e0000000-0000-0000-0000-0000000000a2', null,                  0, null),
  (10, '2026-12-01 09:00+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-01 09:05+09', 3, 0.1),
  (11, '2026-12-01 09:30+09', 'in_progress', 'e0000000-0000-0000-0000-0000000000a1', '2026-12-01 09:35+09', 1, null)
) as v(i, received, status, rep, first_call, rounds, prio);

-- 확정된 재통화: 문의 1, 2는 오늘 이미 시각이 됐고, 문의 5는 내일이다.
insert into core.follow_up (tenant_id, lead_id, round_no, status, scheduled_at, scheduled_by)
select 'e0000000-0000-0000-0000-000000000001', ('e0000000-0000-0000-0002-' || lpad(v.i::text, 12, '0'))::uuid, 2, 'scheduled',
       v.at::timestamptz, 'e0000000-0000-0000-0000-0000000000a1'
from (values (1, '2026-12-08 13:30+09'), (2, '2026-12-08 13:00+09'), (5, '2026-12-09 10:00+09')) as v(i, at);

-- 문의 11의 통화(오늘 14:00에 끝남)와 분석: 목요일 오후 3시쯤 다시 걸어 달라, 주말에 견적을 본다.
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, ended_at, connected, conversation_class, round_no) values
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000211', 'e0000000-0000-0000-0002-000000000011',
   'e0000000-0000-0000-0000-0000000000a1', '2026-12-08 13:50+09', '2026-12-08 14:00+09', true, 'conversation', 1),
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000210', 'e0000000-0000-0000-0002-000000000010',
   'e0000000-0000-0000-0000-0000000000a1', '2026-12-08 13:50+09', '2026-12-08 14:00+09', true, 'conversation', 3),
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000207', 'e0000000-0000-0000-0002-000000000007',
   'e0000000-0000-0000-0000-0000000000a1', '2026-12-08 13:50+09', '2026-12-08 14:00+09', true, 'conversation', 2);
insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count) values
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000311', 'e0000000-0000-0000-0000-000000000211',
   'e0000000-0000-0000-0002-000000000011', 'x', 'x', 'r1', '\x00', 30);
insert into ai.call_analysis (tenant_id, call_id, lead_id, transcript_id, summary, commitments, callback_slot) values
  ('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000211', 'e0000000-0000-0000-0002-000000000011',
   'e0000000-0000-0000-0000-000000000311', '요약',
   '[{"by": "customer", "what": "주말에 견적서 검토", "slot": {"day": {"kind": "period", "period": "weekend"}, "part": "any", "time": null, "approx": true},
      "evidence": [{"from_seq": 20, "to_seq": 21}]}]',
   '{"slot": {"day": {"kind": "weekday", "weekday": 4, "week": "this"}, "part": "afternoon", "time": {"hour": 3, "minute": 0}, "approx": true},
     "evidence": [{"from_seq": 25, "to_seq": 26}]}');

begin;
set local role t_api;
select pg_temp.enter('e0000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare
  got  text;
  want text;
begin
  select string_agg(format('%s|%s|%s|%s|%s', rank, basis, recommended_action,
                           to_char(window_from at time zone 'Asia/Seoul', 'MM-DD HH24:MI'),
                           to_char(window_to at time zone 'Asia/Seoul', 'MM-DD HH24:MI')), E'\n' order by rank)
    into got
  from core.follow_up_candidates('e0000000-0000-0000-0000-000000000211');
  want := concat_ws(E'\n',
    '1|customer_request|call|12-10 14:45|12-10 15:45',
    '2|after_commitment|call|12-14 09:00|12-14 20:00',
    '3|policy_default|call|12-09 14:00|12-09 15:00',
    '4|policy_default|call|12-09 15:00|12-09 17:00',
    '5|policy_default|call|12-09 19:00|12-09 20:00');
  if got is distinct from want then
    raise exception E'재통화 후보가 틀림:\n%\n기대:\n%', got, want;
  end if;

  select string_agg(format('%s|%s', basis, recommended_action), ',') into got
  from core.follow_up_candidates('e0000000-0000-0000-0000-000000000210');
  if got is distinct from 'max_rounds|close' then raise exception '차수가 다 찬 문의의 후보가 틀림: %', got; end if;

  select string_agg(format('%s|%s', basis, recommended_action), ',') into got
  from core.follow_up_candidates('e0000000-0000-0000-0000-000000000207');
  if got is distinct from 'do_not_contact|stop_contact' then raise exception '연락 거부 문의의 후보가 틀림: %', got; end if;
end $$;
rollback;

-- 오늘의 통화 목록(영업사원 1, 지금 14:00).
--   1단: 시각이 된 확정 재통화(문의 2가 13:00, 문의 1이 13:30)
--   2단: 기한 5분 안의 새 문의(문의 3)
--   3단: 나머지(기대값 순: 문의 6 우선순위 0.9, 그다음 성사 점수가 없는 4)
--   빠짐: 내일 확정된 재통화가 있는 5, 연락 거부 7, 성사 8, 다른 담당 9,
--         방금(13:50~14:00) 통화해 최소 간격 2시간이 지나지 않은 10, 11
--   새 목록 규칙(최소 시도, 실패한 칸, 기대값, 재시도 간격)의 자세한 시험은 090_call_list.sql
begin;
set local role t_api;
select pg_temp.enter('e0000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-0000000000a1', 'rep');
do $$
declare got text;
begin
  select string_agg(format('%s:%s', tier, right(lead_id::text, 2)), ' ' order by seq) into got
  from core.rep_worklist(null, '2026-12-08 14:00+09');
  if got is distinct from '1:02 1:01 2:03 3:06 3:04' then
    raise exception '오늘의 통화 목록이 틀림: %', got;
  end if;
end $$;
rollback;
