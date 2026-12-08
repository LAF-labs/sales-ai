-- 110_pipeline.sql
-- 통화 분류와 차수 붙이기(core.label_call), 모델 배치 기록의 형식.
-- 차수는 대화가 성립한 통화에만 한 번 붙고, 다시 돌려도 늘지 않으며, 사람이 정한 결과는 덮지 않는다.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status) values
  ('f7000000-0000-0000-0000-000000000001', 'tenant-pipe-1', '처리 시험 1', 'active'),
  ('f7000000-0000-0000-0000-000000000002', 'tenant-pipe-2', '처리 시험 2', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000007a1', 'sub-pipe-rep', '처리 영업');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000007a1', 'rep', '처리 영업');
insert into core.contact (tenant_id, id) values
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0001-000000000001');
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at) values
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0002-000000000001', 'f7000000-0000-0000-0001-000000000001',
   'assigned', 'f7000000-0000-0000-0000-0000000000a1', '2026-12-07 09:00+09');
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected) values
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0003-000000000001', 'f7000000-0000-0000-0002-000000000001',
   'f7000000-0000-0000-0000-0000000000a1', '2026-12-07 10:00+09', true),
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0003-000000000002', 'f7000000-0000-0000-0002-000000000001',
   'f7000000-0000-0000-0000-0000000000a1', '2026-12-07 15:00+09', true),
  ('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0003-000000000003', 'f7000000-0000-0000-0002-000000000001',
   'f7000000-0000-0000-0000-0000000000a1', '2026-12-08 10:00+09', true);

-- ---------------------------------------------------------------------------
-- 1. 시스템이 아니면 분류할 수 없다.
-- ---------------------------------------------------------------------------
set role t_api;
begin;
select pg_temp.enter('f7000000-0000-0000-0000-000000000001', 'f7000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  begin
    perform core.label_call('f7000000-0000-0000-0003-000000000001', 'conversation', 'positive', 'llm');
    raise exception '영업사원이 통화를 분류함';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 2. 대화가 성립한 첫 통화는 1차, 다시 돌려도 그대로, 다음 대화는 2차. 짧은 통화는 차수가 없다.
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f7000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare r int; n int; s text; f timestamptz;
begin
  r := core.label_call('f7000000-0000-0000-0003-000000000001', 'conversation', 'positive', 'llm');
  if r is distinct from 1 then raise exception '첫 대화의 차수가 1이 아님: %', r; end if;
  select round_count, status, first_call_at into n, s, f from core.lead where id = 'f7000000-0000-0000-0002-000000000001';
  if n <> 1 or s <> 'in_progress' or f <> '2026-12-07 10:00+09' then
    raise exception '첫 대화 뒤 문의 상태가 틀림: % % %', n, s, f;
  end if;

  r := core.label_call('f7000000-0000-0000-0003-000000000001', 'conversation', 'positive', 'llm');
  select round_count into n from core.lead where id = 'f7000000-0000-0000-0002-000000000001';
  if r is distinct from 1 or n <> 1 then raise exception '다시 돌렸더니 차수가 늘어남: % %', r, n; end if;

  r := core.label_call('f7000000-0000-0000-0003-000000000002', 'brief', null, 'rule');
  if r is not null then raise exception '짧은 통화에 차수가 붙음: %', r; end if;
  select round_no into r from core.call where id = 'f7000000-0000-0000-0003-000000000002';
  if r is not null then raise exception '짧은 통화의 round_no가 채워짐: %', r; end if;

  r := core.label_call('f7000000-0000-0000-0003-000000000003', 'conversation', 'callback_requested', 'jev');
  if r is distinct from 2 then raise exception '두 번째 대화의 차수가 2가 아님: %', r; end if;
  select first_call_at into f from core.lead where id = 'f7000000-0000-0000-0002-000000000001';
  if f <> '2026-12-07 10:00+09' then raise exception '첫 통화 시각이 바뀜: %', f; end if;

  -- 결과가 없는 분류는 출처도 비운다.
  select outcome_source into s from core.call where id = 'f7000000-0000-0000-0003-000000000002';
  if s is not null then raise exception '결과 없는 통화에 출처가 남음: %', s; end if;
end $$;

-- 3. 사람이 정한 결과는 AI가 다시 분류해도 그대로다.
update core.call set outcome = 'declined', outcome_source = 'human' where id = 'f7000000-0000-0000-0003-000000000001';
do $$
declare o text; s text;
begin
  perform core.label_call('f7000000-0000-0000-0003-000000000001', 'conversation', 'positive', 'llm');
  select outcome, outcome_source into o, s from core.call where id = 'f7000000-0000-0000-0003-000000000001';
  if o <> 'declined' or s <> 'human' then raise exception '사람이 정한 결과를 덮음: % %', o, s; end if;

  begin
    perform core.label_call('f7000000-0000-0000-0003-000000000001', 'conversation', 'positive', 'human');
    raise exception 'AI 분류가 사람 출처를 씀';
  exception when invalid_parameter_value then null;
  end;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 4. 다른 고객사의 통화는 찾지 못한다.
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f7000000-0000-0000-0000-000000000002', null, 'system');
do $$
declare r int;
begin
  r := core.label_call('f7000000-0000-0000-0003-000000000002', 'conversation', 'positive', 'llm');
  if r is not null then raise exception '다른 고객사의 통화에 차수를 붙임: %', r; end if;
end $$;
rollback;
reset role;
do $$
declare c text;
begin
  select conversation_class into c from core.call where id = 'f7000000-0000-0000-0003-000000000002';
  if c <> 'brief' then raise exception '다른 고객사 컨텍스트에서 통화 분류가 바뀜: %', c; end if;
end $$;

-- ---------------------------------------------------------------------------
-- 5. 모델 배치 기록: 사업자 id 형식, 빈 목록, 수거 시각과 상태의 짝
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    insert into ai.model_batch (tenant_id, task_key, provider, external_id, items)
    values ('f7000000-0000-0000-0000-000000000001', 'call.points', 'fake', 'bad id; drop', '[{"call_id": "x"}]');
    raise exception '형식이 틀린 배치 id를 받음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.model_batch (tenant_id, task_key, provider, external_id, items)
    values ('f7000000-0000-0000-0000-000000000001', 'call.points', 'fake', 'batch_empty', '[]');
    raise exception '빈 배치를 받음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.model_batch (tenant_id, task_key, provider, external_id, items, status)
    values ('f7000000-0000-0000-0000-000000000001', 'call.points', 'fake', 'batch_x', '[{"call_id": "x"}]', 'collected');
    raise exception '수거 시각 없이 수거됨 상태';
  exception when check_violation then null;
  end;
end $$;

