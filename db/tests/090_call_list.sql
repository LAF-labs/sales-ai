-- 090_call_list.sql
-- 연결률 스냅숏(계층 축소, 업종의 시간대 모양)과 통화 목록의 새 규칙(최소 시도, 실패한 칸, 기대값, 재시도 간격).
-- 기준: 2026-12-08(화) 10:30 서울. 지금 칸 = (2 - 1) × 12 + 10 / 2 = 17.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status, industry_pack_key) values
  ('f5000000-0000-0000-0000-000000000001', 'tenant-calllist', '목록 시험', 'active', 'cl_pack');
insert into platform.industry_prior (industry_pack_key, metric, dim, as_of, rate, n_tenants) values
  ('cl_pack', 'connect', '', '2026-12-01', 0.4, 6),
  ('cl_pack', 'connect', 'cell:17', '2026-12-01', 0.6, 6);
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000005a1', 'sub-cl-rep', '목록 영업');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000005a1', 'rep', '목록 영업');
insert into core.follow_up_policy (tenant_id, max_rounds, min_attempts, retry_gaps) values
  ('f5000000-0000-0000-0000-000000000001', 3, 3, '["2 hours", "4 hours", "1 day"]');
insert into core.product (tenant_id, id, name, attributes) values
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0005-000000000001', '큰 상품', '{"unit_value": 300}'),
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0005-000000000002', '작은 상품', '{"unit_value": 100}');
insert into core.contact (tenant_id, id)
select 'f5000000-0000-0000-0000-000000000001', ('f5000000-0000-0000-0001-00000000000' || i)::uuid from generate_series(0, 7) i;
-- 0: 통계용 문의. 1~6: 목록 시험 문의(접수는 모두 지난주)
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at, received_at, first_call_at,
                       priority_score, product_id, closed_at)
select 'f5000000-0000-0000-0000-000000000001', ('f5000000-0000-0000-0002-00000000000' || v.i)::uuid,
       ('f5000000-0000-0000-0001-00000000000' || v.i)::uuid, v.status, 'f5000000-0000-0000-0000-0000000000a1',
       '2026-11-30 09:00+09', '2026-11-30 09:00+09', '2026-11-30 09:05+09', v.prio, v.product::uuid,
       case when v.status = 'won' then timestamptz '2026-12-01 12:00+09' end
from (values
  (0, 'won',         null::real, null),
  (1, 'in_progress', 0.5,  'f5000000-0000-0000-0005-000000000001'),
  (2, 'in_progress', 0.9,  'f5000000-0000-0000-0005-000000000002'),
  (3, 'in_progress', 0.99, null),
  (4, 'in_progress', 0.99, null),
  (5, 'in_progress', 0.99, null),
  (6, 'in_progress', null, null)
) as v(i, status, prio, product);

-- 통계용 통화(문의 0): 칸 17(화 10시)에 10통 중 8 연결, 칸 31(수 14시)에 10통 중 2 연결.
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected)
select 'f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000000', 'f5000000-0000-0000-0000-0000000000a1',
       timestamptz '2026-11-24 10:00+09' + (g || ' minutes')::interval, g <= 8
from generate_series(1, 10) g;
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected)
select 'f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000000', 'f5000000-0000-0000-0000-0000000000a1',
       timestamptz '2026-11-25 14:00+09' + (g || ' minutes')::interval, g <= 2
from generate_series(1, 10) g;

-- 목록 시험 문의의 통화
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected) values
  -- 문의 2: 어제 15시(칸 7) 미연결 1번 → 간격 2시간 지남
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000002', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-07 15:00+09', false),
  -- 문의 3: 지난주 화 10시(칸 17, 지금 칸) 미연결 → 뒤로
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000003', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-01 10:00+09', false),
  -- 문의 4: 미연결 3번(최소 시도를 채움), 마지막은 12-05 → 간격 1일 지남
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000004', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-02 15:00+09', false),
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000004', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-03 15:00+09', false),
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000004', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-05 15:00+09', false),
  -- 문의 5: 한 시간 전 미연결 → 간격 2시간이 지나지 않아 빠짐
  ('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0002-000000000005', 'f5000000-0000-0000-0000-0000000000a1', '2026-12-08 09:30+09', false);

-- ---------------------------------------------------------------------------
-- 1. 연결률 스냅숏
--    고객사: 시도 20(통계) + 목록 문의 5(문의 5의 오늘 통화는 기준일 0시 뒤라 빠진다) = 25, 연결 10.
--            업종 0.4, m 30 → (10 + 12) / 55
--    칸 17: 시도 11(통계 10 + 문의 3), 연결 8. 사전값 = 고객사 × 0.6 / 0.4(업종의 시간대 모양)
--    칸 31(수 14~16시): 시도 11(통계 10 + 문의 4의 12-02), 연결 2. 업종 칸 값이 없어 사전값 = 고객사
-- ---------------------------------------------------------------------------
set role t_api;
begin;
select pg_temp.enter('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  begin
    perform core.refresh_connect_stat('2026-12-08');
    raise exception '영업사원이 연결률을 계산함';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f5000000-0000-0000-0000-000000000001', null, 'system');
select core.refresh_connect_stat('2026-12-08') as n \gset
do $$
declare
  t record;
  c17 record;
  c31 record;
  c0 record;
  v_t double precision := (10 + 30 * 0.4) / (25 + 30.0);
begin
  select * into t from core.connect_stat where cell = -1;
  select * into c17 from core.connect_stat where cell = 17;
  select * into c31 from core.connect_stat where cell = 31;
  select * into c0 from core.connect_stat where cell = 0;
  if (select count(*) from core.connect_stat where as_of = '2026-12-08') <> 85 then
    raise exception '칸이 85개(전체 + 84)가 아님';
  end if;
  if t.attempts <> 25 or t.connects <> 10 or t.prior_source <> 'industry' or abs(t.rate - v_t) > 1e-9 then
    raise exception '고객사 연결률이 틀림: % % % %', t.attempts, t.connects, t.prior_source, t.rate;
  end if;
  if c17.attempts <> 11 or c17.prior_source <> 'industry_profile' or abs(c17.prior_rate - v_t * 1.5) > 1e-9
     or abs(c17.rate - (8 + 30 * v_t * 1.5) / 41) > 1e-9 then
    raise exception '칸 17이 틀림: % % % %', c17.attempts, c17.prior_source, c17.prior_rate, c17.rate;
  end if;
  if c31.attempts <> 11 or c31.prior_source <> 'tenant' or abs(c31.rate - (2 + 30 * v_t) / 41) > 1e-9 then
    raise exception '칸 31이 틀림: % %', c31.prior_source, c31.rate;
  end if;
  if c0.attempts <> 0 or abs(c0.rate - v_t) > 1e-9 then
    raise exception '통화 없는 칸이 고객사 값이 아님: %', c0.rate;
  end if;
  -- 같은 날 다시 계산해도 같다.
  perform core.refresh_connect_stat('2026-12-08');
  if (select rate from core.connect_stat where cell = 17 and as_of = '2026-12-08') <> c17.rate then
    raise exception '다시 계산한 값이 다름';
  end if;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 2. 통화 목록(영업사원, 화 10:30)
--    최소 시도 전이고 지금 칸에서 실패한 적 없는 문의: 기대값 순
--      문의 1: 연결 확률 c17(시도 0) × 0.5 × 단가 300 / 평균 200 = 1.5
--      문의 2: (0 + 3 × c17) / 4 × 0.9 × 100 / 200
--      문의 6: 성사 점수 없음(고객사 성사율도 없음) → 기대값 없음, 그 묶음의 맨 뒤
--    그다음 지금 칸에서 실패한 문의 3, 마지막으로 최소 시도를 채운 문의 4. 문의 5는 간격이 지나지 않아 빠진다.
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f5000000-0000-0000-0000-000000000001', 'f5000000-0000-0000-0000-0000000000a1', 'rep');
do $$
declare
  got text;
  c17 double precision := (select rate from core.connect_stat where cell = 17 and as_of = '2026-12-08');
  r record;
begin
  if c17 is null then raise exception '영업사원이 연결률 스냅숏을 못 읽음'; end if;
  select string_agg(format('%s:%s', tier, right(lead_id::text, 1)), ' ' order by seq) into got
  from core.rep_worklist(null, '2026-12-08 10:30+09');
  if got is distinct from '3:1 3:2 3:6 3:3 3:4' then
    raise exception '통화 목록 순서가 틀림: %', got;
  end if;
  select * into r from core.rep_worklist(null, '2026-12-08 10:30+09') w where right(w.lead_id::text, 1) = '1';
  if abs(r.p_connect - c17) > 1e-9 or abs(r.expected_value - c17 * 0.5 * 1.5) > 1e-6 or r.attempts <> 0 then
    raise exception '문의 1의 기대값이 틀림: % % %', r.p_connect, r.expected_value, r.attempts;
  end if;
  select * into r from core.rep_worklist(null, '2026-12-08 10:30+09') w where right(w.lead_id::text, 1) = '2';
  if abs(r.p_connect - 3 * c17 / 4) > 1e-9 then
    raise exception '문의 단위 축소가 틀림: %', r.p_connect;
  end if;
  -- 문의 5는 11:30이 지나면 돌아온다.
  if not exists (select 1 from core.rep_worklist(null, '2026-12-08 11:31+09') w where right(w.lead_id::text, 1) = '5') then
    raise exception '간격이 지난 문의가 돌아오지 않음';
  end if;
  begin
    insert into core.connect_stat (tenant_id, as_of, cell, attempts, connects, prior_source, m, rate)
    values ('f5000000-0000-0000-0000-000000000001', '2026-12-09', -1, 0, 0, 'none', 0, 0.9);
    raise exception '영업사원이 연결률을 씀';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;
reset role;
