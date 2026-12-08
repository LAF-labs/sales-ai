-- 080_industry_priors.sql
-- 업종 집계 초기값: 5곳 이상, 한 곳 20% 상한, 매월 1일만, 기여를 끈 곳은 빼되 초기값은 받는다, 응용은 부를 수 없다.

\set ON_ERROR_STOP on
\ir lib/context.psql

-- ---------------------------------------------------------------------------
-- 1. 비중 상한 가중 평균
-- ---------------------------------------------------------------------------
do $$
begin
  -- 한 곳이 표본의 대부분이어도 20%만 반영된다: 0.2 × 1 + 0.8 × 0 = 0.2
  if abs(platform.capped_mean('{1,0,0,0,0,0}', '{1000,10,10,10,10,10}', 0.2) - 0.2) > 1e-9 then
    raise exception '상한이 적용되지 않음: %', platform.capped_mean('{1,0,0,0,0,0}', '{1000,10,10,10,10,10}', 0.2);
  end if;
  -- 상한에 걸리지 않으면 보통의 가중 평균
  if abs(platform.capped_mean('{0.1,0.2,0.3,0.4,0.5,0.6}', '{1,1,1,1,1,1}', 0.2) - 0.35) > 1e-9 then
    raise exception '보통 가중 평균이 틀림';
  end if;
  -- 연쇄: 둘이 넘으면 둘 다 자르고 나머지에 나눈다. 가중 {40, 40, 10, 5, 5} → {0.2, 0.2, 0.3, 0.15, 0.15}
  if abs(platform.capped_mean('{1,1,0,0,0}', '{40,40,10,5,5}', 0.2) - 0.4) > 1e-9 then
    raise exception '연쇄 상한이 틀림: %', platform.capped_mean('{1,1,0,0,0}', '{40,40,10,5,5}', 0.2);
  end if;
  -- 상한을 지킬 수 없으면(4곳 × 20% < 1) 값이 없다
  if platform.capped_mean('{1,0,0,0}', '{1,1,1,1}', 0.2) is not null then
    raise exception '4곳으로 상한 평균을 냄';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 2. 집계: 업종 test_pack에 고객사 7곳. 1~5는 기여, 6은 기여를 끔, 7은 표본 부족.
--    2026-11-03(화) 10:00 서울 → 칸 (2 - 1) × 12 + 5 = 17
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status, industry_pack_key, settings)
select ('f4000000-0000-0000-0000-00000000000' || i)::uuid, 'tenant-prior-' || i, '초기값 시험 ' || i, 'active', 'test_pack',
       case when i = 6 then '{"share_industry_stats": false}'::jsonb else '{}'::jsonb end
from generate_series(1, 7) i;
insert into platform.user_account (id, auth_subject, display_name)
select ('00000000-0000-0000-0000-0000000004a' || i)::uuid, 'sub-prior-' || i, '초기값 영업 ' || i from generate_series(1, 7) i;
insert into core.membership (tenant_id, id, user_id, role, display_name)
select ('f4000000-0000-0000-0000-00000000000' || i)::uuid, ('f4000000-0000-0000-0000-0000000000a' || i)::uuid,
       ('00000000-0000-0000-0000-0000000004a' || i)::uuid, 'rep', '영업'
from generate_series(1, 7) i;
insert into core.contact (tenant_id, id)
select ('f4000000-0000-0000-0000-00000000000' || i)::uuid, ('f4000000-0000-0000-0001-00000000000' || i)::uuid from generate_series(1, 7) i;
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at, received_at)
select ('f4000000-0000-0000-0000-00000000000' || i)::uuid, ('f4000000-0000-0000-0002-00000000000' || i)::uuid,
       ('f4000000-0000-0000-0001-00000000000' || i)::uuid, 'in_progress', ('f4000000-0000-0000-0000-0000000000a' || i)::uuid,
       '2026-11-01', '2026-11-01'
from generate_series(1, 7) i;

-- 고객사 i의 칸 17 발신 통화: 1번은 1,000통에 모두 연결, 2~6번은 30통에 연결 0, 7번은 10통(기여 기준 미달).
insert into core.call (tenant_id, lead_id, membership_id, started_at, connected)
select ('f4000000-0000-0000-0000-00000000000' || v.i)::uuid, ('f4000000-0000-0000-0002-00000000000' || v.i)::uuid,
       ('f4000000-0000-0000-0000-0000000000a' || v.i)::uuid, timestamptz '2026-11-03 10:00+09' + (g || ' seconds')::interval,
       v.i = 1
from (values (1, 1000), (2, 30), (3, 30), (4, 30), (5, 30), (6, 30), (7, 10)) as v(i, n)
cross join lateral generate_series(1, v.n) g;

-- 응용과 분석 역할은 부를 수 없다.
set role t_api;
do $$
begin
  begin
    perform platform.refresh_industry_priors('2026-12-01');
    raise exception '응용이 업종 집계를 부름';
  exception when insufficient_privilege then null;
  end;
  begin
    perform count(*) from core.call;
    if (select count(*) from core.call) <> 0 then raise exception '컨텍스트 없이 통화가 보임'; end if;
  end;
end $$;
reset role;

set role t_console;
do $$
begin
  begin
    perform platform.refresh_industry_priors('2026-12-02');
    raise exception '매월 1일이 아닌 날에 계산함';
  exception when check_violation then null;
  end;
end $$;

-- 11월 1일 기준: 통화가 아직 없다(기여 0곳). 아무것도 쓰지 않는다.
do $$
begin
  if platform.refresh_industry_priors('2026-11-01') <> 0 then
    raise exception '기여 고객사가 없는 달에 값이 생김';
  end if;
end $$;
reset role;
-- 5번이 기여를 끄면 칸 17의 기여는 4곳(1~4)이 되어 아무것도 쓰지 않는다. 시험 뒤 되돌린다.
begin;
update platform.tenant set settings = '{"share_industry_stats": false}' where id = 'f4000000-0000-0000-0000-000000000005';
set local role t_console;
do $$
begin
  if platform.refresh_industry_priors('2026-12-01') <> 0 then
    raise exception '기여 고객사 4곳으로 초기값을 씀';
  end if;
end $$;
rollback;
set role t_console;

-- 12월 1일 기준: 칸 17과 전체 연결률이 5곳(1~5)으로 생긴다. 6번(기여 끔)과 7번(표본 부족)은 빠진다.
select platform.refresh_industry_priors('2026-12-01') as written \gset
do $$
declare
  r record;
begin
  select * into r from platform.industry_prior where industry_pack_key = 'test_pack' and metric = 'connect' and dim = 'cell:17';
  if not found then raise exception '칸 연결률 초기값이 없음'; end if;
  if r.n_tenants <> 5 then raise exception '기여 고객사 수가 틀림: %', r.n_tenants; end if;
  -- 1번은 1,000통 중 1,000 연결이지만 20%만: 0.2 × 1 + 0.8 × 0 = 0.2
  if abs(r.rate - 0.2) > 1e-9 then raise exception '한 곳 상한이 적용되지 않음: %', r.rate; end if;
  if (select count(*) from platform.industry_prior where industry_pack_key = 'test_pack' and metric = 'won') <> 0 then
    raise exception '종결 문의가 없는데 성사율 초기값이 생김';
  end if;
  -- 같은 달을 다시 계산해도 바뀌지 않는다.
  if platform.refresh_industry_priors('2026-12-01') <> 0 then raise exception '같은 달 값을 다시 씀'; end if;
end $$;
reset role;

-- 6번(기여를 끔)도 초기값은 받는다. 다른 업종은 받지 않는다.
set role t_api;
begin;
select pg_temp.enter('f4000000-0000-0000-0000-000000000006', null, 'system');
do $$
declare
  r record;
begin
  select * into r from kb.tenant_prior('connect', 'cell:17', '2026-12-08');
  if r.source <> 'industry' or abs(r.rate - 0.2) > 1e-9 then
    raise exception '기여를 끈 고객사가 초기값을 못 받음: % %', r.source, r.rate;
  end if;
  select * into r from kb.tenant_prior('connect', 'cell:17', '2026-11-20');
  if r.source <> 'none' then
    raise exception '기준일 뒤의 초기값을 읽음: %', r.source;
  end if;
end $$;
commit;
reset role;
insert into platform.tenant (id, slug, name, status, industry_pack_key) values
  ('f4000000-0000-0000-0000-000000000008', 'tenant-prior-other', '다른 업종', 'active', 'other_pack');
set role t_api;
begin;
select pg_temp.enter('f4000000-0000-0000-0000-000000000008', null, 'system');
do $$
begin
  if (select source from kb.tenant_prior('connect', 'cell:17', '2026-12-08')) <> 'none' then
    raise exception '다른 업종의 초기값을 읽음';
  end if;
end $$;
commit;
-- 응용이 보는 것은 숫자뿐이다(고객사 id 칸이 없다).
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'platform' and table_name = 'industry_prior' and column_name = 'tenant_id') then
    raise exception '업종 초기값에 고객사 칸이 있음';
  end if;
end $$;
reset role;
