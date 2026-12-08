-- 060_routing.sql
-- 모델 경로표와 관문, 결정 난수, 프롬프트 고르기, 단계 실행 기록, 결정 기록, 고객사 프롬프트 블록.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status, ai_channel) values
  ('f2000000-0000-0000-0000-000000000001', 'tenant-route-1', '경로 시험 1', 'active', 'standard'),
  ('f2000000-0000-0000-0000-000000000002', 'tenant-route-2', '경로 시험 2', 'active', 'premium');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000002a1', 'sub-route-rep', '경로 영업'),
  ('00000000-0000-0000-0000-0000000002a2', 'sub-route-leader', '경로 리더');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000002a1', 'rep', '경로 영업'),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000002a2', 'leader', '경로 리더');
insert into core.contact (tenant_id, id) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0001-000000000001'),
  ('f2000000-0000-0000-0000-000000000002', 'f2000000-0000-0000-0001-000000000002');
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0002-000000000001', 'f2000000-0000-0000-0001-000000000001',
   'in_progress', 'f2000000-0000-0000-0000-0000000000a1', now()),
  ('f2000000-0000-0000-0000-000000000002', 'f2000000-0000-0000-0002-000000000002', 'f2000000-0000-0000-0001-000000000002',
   'new', null, null);
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, round_no) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'f2000000-0000-0000-0002-000000000001',
   'f2000000-0000-0000-0000-0000000000a1', now(), true, 1);

-- ---------------------------------------------------------------------------
-- 1. 경로표의 관문
-- ---------------------------------------------------------------------------
insert into platform.ai_task (key, description, kind) values
  ('test.route', '경로 시험', 'generate'), ('test.other', '다른 과제', 'generate');
insert into platform.prompt_version (id, task_key, version, provider, model, system_prompt, content_hash, status) values
  ('f2000000-0000-0000-0009-000000000001', 'test.route', 1, 'fake', 'fake-model-1', '자리 표시', 'h1', 'active'),
  ('f2000000-0000-0000-0009-000000000002', 'test.route', 2, 'fake', 'fake-model-2', '자리 표시', 'h2', 'shadow'),
  ('f2000000-0000-0000-0009-000000000003', 'test.route', 3, 'fake', 'fake-model-3', '자리 표시', 'h3', 'draft'),
  ('f2000000-0000-0000-0009-000000000009', 'test.other', 1, 'fake', 'fake-model-1', '자리 표시', 'h9', 'active');

create or replace function pg_temp.expect_route_error(p_name text, p_sql text) returns void
language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when check_violation or foreign_key_violation then
    return;
  end;
  raise exception '경로 관문이 막지 못함: %', p_name;
end $$;

select pg_temp.expect_route_error('정답 세트 없이 첫 버전 active',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
     values ('test.route', 'standard', 'active', 'f2000000-0000-0000-0009-000000000001')$q$);
insert into platform.eval_run (prompt_version_id, stage, metrics, passed)
values ('f2000000-0000-0000-0009-000000000001', 'gold', '{"n": 50}', true);
-- 첫 버전은 정답 세트만 통과하면 active로 켤 수 있다(비교할 기준 버전이 없다).
insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
values ('test.route', 'standard', 'active', 'f2000000-0000-0000-0009-000000000001');

select pg_temp.expect_route_error('초안 버전',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
     values ('test.route', 'standard', 'shadow', 'f2000000-0000-0000-0009-000000000003')$q$);
select pg_temp.expect_route_error('다른 과제의 버전',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
     values ('test.route', 'standard', 'shadow', 'f2000000-0000-0000-0009-000000000009')$q$);
select pg_temp.expect_route_error('정답 세트 없이 그림자',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
     values ('test.route', 'standard', 'shadow', 'f2000000-0000-0000-0009-000000000002')$q$);
insert into platform.eval_run (prompt_version_id, stage, metrics, passed)
values ('f2000000-0000-0000-0009-000000000002', 'gold', '{"n": 50}', false);
select pg_temp.expect_route_error('정답 세트에서 떨어진 버전을 그림자로',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
     values ('test.route', 'standard', 'shadow', 'f2000000-0000-0000-0009-000000000002')$q$);
insert into platform.eval_run (prompt_version_id, stage, metrics, passed)
values ('f2000000-0000-0000-0009-000000000002', 'gold', '{"n": 50}', true);
insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
values ('test.route', 'standard', 'shadow', 'f2000000-0000-0000-0009-000000000002');
select pg_temp.expect_route_error('그림자 상태의 버전을 일부 적용',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id, share)
     values ('test.route', 'standard', 'canary', 'f2000000-0000-0000-0009-000000000002', 0.3)$q$);
update platform.prompt_version set status = 'active' where id = 'f2000000-0000-0000-0009-000000000002';
select pg_temp.expect_route_error('그림자를 거치지 않은 일부 적용',
  $q$insert into platform.prompt_route (task_key, channel, lane, prompt_version_id, share)
     values ('test.route', 'standard', 'canary', 'f2000000-0000-0000-0009-000000000002', 0.3)$q$);
insert into platform.eval_run (prompt_version_id, stage, metrics, passed)
values ('f2000000-0000-0000-0009-000000000002', 'shadow', '{"n": 400}', true);
select pg_temp.expect_route_error('active 차선에 비율',
  $q$update platform.prompt_route set share = 0.5 where task_key = 'test.route' and lane = 'active'$q$);
insert into platform.prompt_route (task_key, channel, lane, prompt_version_id, share)
values ('test.route', 'standard', 'canary', 'f2000000-0000-0000-0009-000000000002', 0.3);

-- 일부 적용을 거치지 않은 버전은 active가 될 수 없다. 지우고 다시 넣어도 마찬가지다.
select pg_temp.expect_route_error('일부 적용 없이 active로 교체',
  $q$update platform.prompt_route set prompt_version_id = 'f2000000-0000-0000-0009-000000000002'
     where task_key = 'test.route' and channel = 'standard' and lane = 'active'$q$);
do $$
begin
  delete from platform.prompt_route where task_key = 'test.route' and channel = 'standard' and lane = 'active';
  begin
    insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
    values ('test.route', 'standard', 'active', 'f2000000-0000-0000-0009-000000000002');
    raise exception '경로를 지우고 다시 넣어 관문을 건너뜀';
  exception when check_violation then null;
  end;
  raise exception 'rollback' using errcode = 'P0001', hint = 'undo';
exception when raise_exception then
  if sqlerrm <> 'rollback' then raise; end if;
end $$;
do $$
begin
  if (select prompt_version_id from platform.prompt_route
      where task_key = 'test.route' and channel = 'standard' and lane = 'active')
     is distinct from 'f2000000-0000-0000-0009-000000000001' then
    raise exception '시험 되돌리기가 안 됨';
  end if;
end $$;

-- 관문 기록은 버전에 붙으므로 다른 채널에도 올릴 수 있다.
insert into platform.prompt_route (task_key, channel, lane, prompt_version_id)
values ('test.route', 'premium', 'active', 'f2000000-0000-0000-0009-000000000001');

-- ---------------------------------------------------------------------------
-- 2. 결정 난수
-- ---------------------------------------------------------------------------
do $$
begin
  if (select count(*) from app.tenant_seed where tenant_id in ('f2000000-0000-0000-0000-000000000001',
                                                              'f2000000-0000-0000-0000-000000000002')) <> 2 then
    raise exception '새 고객사에 난수 비밀값이 만들어지지 않음';
  end if;
end $$;

set role t_api;
do $$
begin
  begin
    perform app.decision_draw('points_control', 'f2000000-0000-0000-0002-000000000001', 1);
    raise exception '컨텍스트 없이 난수를 얻음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform count(*) from app.tenant_seed;
    raise exception '응용이 난수 비밀값을 읽음';
  exception when insufficient_privilege then null;
  end;
end $$;

begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
create temp table draws_1 as
select i, app.decision_draw('points_control', ('f2000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid, 1) as d
from generate_series(1, 2000) i;
do $$
declare
  a double precision := app.decision_draw('points_control', 'f2000000-0000-0000-0002-000000000001', 1);
begin
  if a <> app.decision_draw('points_control', 'f2000000-0000-0000-0002-000000000001', 1) then
    raise exception '같은 입력에 다른 난수';
  end if;
  if a = app.decision_draw('points_control', 'f2000000-0000-0000-0002-000000000001', 2)
     or a = app.decision_draw('follow_up.timing', 'f2000000-0000-0000-0002-000000000001', 1) then
    raise exception '순번이나 종류가 달라도 같은 난수';
  end if;
  if (select min(d) < 0 or max(d) >= 1 from draws_1) then
    raise exception '난수가 [0, 1)을 벗어남';
  end if;
  if (select abs(avg(d) - 0.5) > 0.03 or count(distinct d) < 2000 from draws_1) then
    raise exception '난수가 고르지 않음';
  end if;
  begin
    perform app.decision_draw('Bad Kind!', 'f2000000-0000-0000-0002-000000000001', 1);
    raise exception '잘못된 종류 이름을 받음';
  exception when raise_exception then
    if sqlerrm not like 'invalid decision kind%' then raise; end if;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000002', null, 'system');
do $$
begin
  -- 고객사 비밀값이 다르므로 같은 (종류, 대상, 순번)이라도 다른 값이다.
  if (select count(*) from draws_1
      where d = app.decision_draw('points_control', ('f2000000-0000-0000-0002-' || lpad(i::text, 12, '0'))::uuid, 1)) > 0 then
    raise exception '다른 고객사에서 같은 난수';
  end if;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 3. 프롬프트 고르기
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
create temp table picks_1 as
select i, r.lane, r.is_primary, r.prompt_version_id
from generate_series(1, 1000) i,
     lateral app.resolve_prompt('test.route', ('f2000000-0000-0000-0003-' || lpad(i::text, 12, '0'))::uuid) r;
do $$
declare
  v_canary double precision;
begin
  -- 주 차선이 active면 그림자(v2)가 한 줄 더, 주 차선이 canary(v2)면 같은 버전을 두 번 돌리지 않는다.
  if exists (select 1 from picks_1 group by i
             having count(*) filter (where is_primary) <> 1
                 or count(*) <> case when bool_or(is_primary and lane = 'canary') then 1 else 2 end) then
    raise exception '대상마다 주 차선 하나, 다른 버전일 때만 그림자 하나가 아님';
  end if;
  if exists (select 1 from picks_1 where lane = 'shadow' and is_primary) then
    raise exception '그림자가 주 차선이 됨';
  end if;
  select avg((lane = 'canary')::int) into v_canary from picks_1 where is_primary;
  if v_canary not between 0.25 and 0.35 then
    raise exception '일부 적용 비율이 어긋남: %', v_canary;
  end if;
  -- 같은 대상은 늘 같은 차선이다.
  if exists (select 1 from picks_1 p
             cross join lateral app.resolve_prompt('test.route', ('f2000000-0000-0000-0003-' || lpad(p.i::text, 12, '0'))::uuid) r
             where p.is_primary and r.is_primary and r.lane <> p.lane) then
    raise exception '같은 대상의 차선이 바뀜';
  end if;
  if exists (select 1 from app.resolve_prompt('test.route', 'f2000000-0000-0000-0003-000000000001') r
             where r.system_prompt is null or r.model is null) then
    raise exception '경로에 프롬프트 내용이 빠짐';
  end if;
end $$;
commit;

begin;
-- premium 채널: test.route는 premium 경로가 있고, test.other는 없어서 standard로 떨어진다(standard도 없으면 빈 결과).
select pg_temp.enter('f2000000-0000-0000-0000-000000000002', null, 'system');
do $$
begin
  if (select count(*) from app.resolve_prompt('test.route', 'f2000000-0000-0000-0003-000000000001')) <> 1
     or (select lane from app.resolve_prompt('test.route', 'f2000000-0000-0000-0003-000000000001')) <> 'active' then
    raise exception 'premium 채널의 경로가 아님';
  end if;
  if exists (select 1 from app.resolve_prompt('test.other', 'f2000000-0000-0000-0003-000000000001')) then
    raise exception '경로가 없는 과제에 버전이 나옴';
  end if;
end $$;
commit;
reset role;

-- ---------------------------------------------------------------------------
-- 4. 단계 실행 기록과 결정 기록
-- ---------------------------------------------------------------------------
set role t_api;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status, finished_at) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'comprehend', 1, sha256('x'), 'failed', now()),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'comprehend', 1, sha256('x'), 'failed', now()),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'comprehend', 1, sha256('x'), 'ok', now()),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'comprehend', 2, sha256('x'), 'ok', now());
do $$
begin
  begin
    insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status)
    values ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'comprehend', 1, sha256('x'), 'skipped');
    raise exception '같은 입력의 정본이 둘';
  exception when unique_violation then null;
  end;
  begin
    insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status, note)
    values ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'scan', 1, sha256('x'), 'failed',
            '고객이 가격이 비싸다고 함');
    raise exception '실행 기록 메모에 내용이 들어감';
  exception when check_violation then null;
  end;
end $$;
insert into ai.decision (tenant_id, kind, lead_id, call_id, policy, draw, inputs, output, input_hash) values
  ('f2000000-0000-0000-0000-000000000001', 'points.control', 'f2000000-0000-0000-0002-000000000001',
   'f2000000-0000-0000-0003-000000000001', 'points_control@1', 0.42, '{"share": 0.1}', '{"control": false}', sha256('d1'));
do $$
begin
  begin
    insert into ai.decision (tenant_id, kind, lead_id, policy, inputs, output, input_hash) values
      ('f2000000-0000-0000-0000-000000000001', 'points.control', 'f2000000-0000-0000-0002-000000000001',
       'points_control@1', '{"share": 0.1}', '{"control": true}', sha256('d1'));
    raise exception '같은 입력에 결정이 둘';
  exception when unique_violation then null;
  end;
  begin
    insert into ai.decision (tenant_id, kind, lead_id, policy, inputs, output, input_hash) values
      ('f2000000-0000-0000-0000-000000000001', 'points.control', 'f2000000-0000-0000-0002-000000000001',
       'points_control', '{}', '{}', sha256('d2'));
    raise exception '버전 없는 정책 이름을 받음';
  exception when check_violation then null;
  end;
  -- 다른 고객사의 문의를 가리킬 수 없다(복합 외래키).
  begin
    insert into ai.decision (tenant_id, kind, lead_id, policy, inputs, output, input_hash) values
      ('f2000000-0000-0000-0000-000000000001', 'points.control', 'f2000000-0000-0000-0002-000000000002',
       'points_control@1', '{}', '{}', sha256('d3'));
    raise exception '다른 고객사의 문의에 결정을 붙임';
  exception when foreign_key_violation then null;
  end;
end $$;
commit;

-- 영업사원은 실행 기록과 결정 기록을 못 보고 못 쓴다. 리더는 본다.
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  if (select count(*) from ai.stage_run) + (select count(*) from ai.decision) <> 0 then
    raise exception '영업사원이 실행 기록을 봄';
  end if;
  begin
    insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status)
    values ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0003-000000000001', 'scan', 1, sha256('r'), 'ok');
    raise exception '영업사원이 실행 기록을 씀';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0000-0000000000a2', 'leader');
do $$
begin
  if (select count(*) from ai.stage_run) <> 4 or (select count(*) from ai.decision) <> 1 then
    raise exception '리더가 실행 기록을 못 봄';
  end if;
end $$;
commit;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000002', null, 'system');
do $$
begin
  if (select count(*) from ai.stage_run) + (select count(*) from ai.decision) <> 0 then
    raise exception '다른 고객사의 실행 기록이 보임';
  end if;
end $$;
commit;
reset role;

-- ---------------------------------------------------------------------------
-- 5. 고객사 프롬프트 블록: 하루에 한 번, 그날은 고정, 상태는 넣지 않는다
-- ---------------------------------------------------------------------------
insert into kb.concept (tenant_id, id, ctype, key, label, description, status) values
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0004-000000000002', 'objection', 'price_high', '가격 부담', '비싸다고 느낀다', 'active'),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0004-000000000001', 'need', 'fast_install', '빠른 설치', '이번 달 안에 설치', 'dormant'),
  ('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0004-000000000003', 'topic', 'warranty', '보증', '보증 기간', 'candidate');
insert into core.custom_field_def (tenant_id, entity, key, label, dtype, options, extract_from_calls, description) values
  ('f2000000-0000-0000-0000-000000000001', 'lead', 'budget_band', '예산대', 'select', '["low", "mid", "high"]', true,
   '고객이 말한 예산 범위');

set role t_api;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', 'f2000000-0000-0000-0000-0000000000a2', 'leader');
do $$
begin
  begin
    perform ai.refresh_prompt_block('2026-12-08');
    raise exception '시스템이 아닌 역할이 블록을 만듦';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
create temp table block_1 as select ai.refresh_prompt_block('2026-12-08') as h;
do $$
declare
  v text := (select content from ai.prompt_block where as_of = '2026-12-08');
begin
  -- id 순서: fast_install(…0001)이 price_high(…0002)보다 먼저. 쉬는 개념은 들어가고 후보는 빠진다. 상태 낱말은 없다.
  if position('fast_install' in v) = 0 or position('fast_install' in v) > position('price_high' in v) then
    raise exception '개념 목록이 id 순서가 아니거나 쉬는 개념이 빠짐: %', v;
  end if;
  if position('warranty' in v) > 0 or position('dormant' in v) > 0 or position('active' in v) > 0 then
    raise exception '블록에 후보 개념이나 상태가 들어감: %', v;
  end if;
  if position('budget_band' in v) = 0 then
    raise exception '사실 항목이 빠짐';
  end if;
end $$;
commit;
reset role;

-- 낮에 개념이 바뀌어도 그날 블록은 그대로다. 다음 날 블록에 반영된다.
update kb.concept set description = '비싸다고 느끼거나 할부를 묻는다'
where tenant_id = 'f2000000-0000-0000-0000-000000000001' and key = 'price_high';
set role t_api;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
do $$
begin
  if ai.refresh_prompt_block('2026-12-08') <> (select h from block_1) then
    raise exception '같은 날 블록이 바뀜';
  end if;
  if ai.refresh_prompt_block('2026-12-09') = (select h from block_1) then
    raise exception '다음 날 블록에 변경이 반영되지 않음';
  end if;
end $$;
commit;
-- 개념이 쉬는 상태로 바뀌어도 블록의 바이트는 같다(캐시가 깨지지 않는다).
reset role;
update kb.concept set status = 'active' where tenant_id = 'f2000000-0000-0000-0000-000000000001' and key = 'fast_install';
set role t_api;
begin;
select pg_temp.enter('f2000000-0000-0000-0000-000000000001', null, 'system');
do $$
begin
  if ai.refresh_prompt_block('2026-12-10') <> ai.refresh_prompt_block('2026-12-09') then
    raise exception '개념 상태만 바뀌었는데 블록이 바뀜';
  end if;
end $$;
commit;
reset role;

-- ---------------------------------------------------------------------------
-- 6. 단가표
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    insert into platform.model_price (provider, model, effective_from, input_per_mtok, long_input_threshold, source)
    values ('fake', 'fake-model-1', '2026-12-01', 1, 100000, '시험');
    raise exception '긴 입력 기준만 있고 단가가 없는 행을 받음';
  exception when check_violation then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 7. 등록한 정의는 고치지 않는다: 상태만 바뀌고, 내용 해시는 DB가 계산한다
-- ---------------------------------------------------------------------------
do $$
declare
  v_hash text;
begin
  select content_hash into v_hash from platform.prompt_version where id = 'f2000000-0000-0000-0009-000000000003';
  if v_hash = 'h3' or v_hash !~ '^[0-9a-f]{64}$' then
    raise exception '내용 해시를 넣는 쪽이 정함: %', v_hash;
  end if;
  -- 같은 내용이면 같은 해시(과제가 달라지면 다른 해시)
  if v_hash <> encode(sha256(convert_to(jsonb_build_array('test.route', 'fake', 'fake-model-3', '{}'::jsonb, '자리 표시', null::jsonb)::text, 'UTF8')), 'hex') then
    raise exception '내용 해시의 정의가 바뀜';
  end if;
  update platform.prompt_version set status = 'retired' where id = 'f2000000-0000-0000-0009-000000000003';
  begin
    update platform.prompt_version set system_prompt = '고친 지시' where id = 'f2000000-0000-0000-0009-000000000003';
    raise exception '프롬프트 버전의 내용을 고침';
  exception when check_violation then null;
  end;
  begin
    update platform.prompt_version set params = '{"max_tokens": 9}' where id = 'f2000000-0000-0000-0009-000000000003';
    raise exception '프롬프트 버전의 설정을 고침';
  exception when check_violation then null;
  end;
  begin
    update platform.prompt_version set content_hash = 'x' where id = 'f2000000-0000-0000-0009-000000000003';
    if (select content_hash from platform.prompt_version where id = 'f2000000-0000-0000-0009-000000000003') <> v_hash then
      raise exception '내용 해시를 손으로 바꿈';
    end if;
  end;
end $$;

insert into platform.question_def (key, version, qtype, instructions, status) values
  ('test.q', 1, 'noul', 'Did the customer ask a question?', 'draft'),
  ('test.q2', 1, 'noul', 'Did the rep ask a question?', 'draft');
insert into platform.question_set (id, key, version, model, status) values
  ('f2000000-0000-0000-000a-000000000001', 'test.set', 1, 'fake-judge-1', 'draft');
insert into platform.question_set_member (set_id, question_key, question_version) values
  ('f2000000-0000-0000-000a-000000000001', 'test.q', 1);
update platform.question_set set status = 'shadow' where id = 'f2000000-0000-0000-000a-000000000001';
insert into platform.industry_pack (key, version, title, content) values ('test_pack', 1, '시험 팩', '{"prompt_layer": "가"}');
do $$
begin
  update platform.question_def set status = 'active' where key = 'test.q';
  begin
    update platform.question_def set instructions = 'Changed?' where key = 'test.q';
    raise exception '질문의 문구를 고침';
  exception when check_violation then null;
  end;
  begin
    update platform.question_set set model = 'fake-judge-2' where id = 'f2000000-0000-0000-000a-000000000001';
    raise exception '판단 묶음의 모델을 고침';
  exception when check_violation then null;
  end;
  begin
    delete from platform.question_set_member where set_id = 'f2000000-0000-0000-000a-000000000001';
    raise exception '초안이 아닌 묶음의 구성원을 뺌';
  exception when check_violation then null;
  end;
  begin
    insert into platform.question_set_member (set_id, question_key, question_version) values
      ('f2000000-0000-0000-000a-000000000001', 'test.q2', 1);
    raise exception '초안이 아닌 묶음에 구성원을 더함';
  exception when check_violation then null;
  end;
  update platform.industry_pack set status = 'active' where key = 'test_pack';
  begin
    update platform.industry_pack set content = '{"prompt_layer": "나"}' where key = 'test_pack';
    raise exception '업종 팩의 내용을 고침';
  exception when check_violation then null;
  end;
end $$;
