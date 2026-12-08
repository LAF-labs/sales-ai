-- 140_pipeline.sql
-- 통화 파이프라인이 쓰는 SQL: 통화 라벨과 차수, 모델 배치 제출 기록.
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 3장

set role app_owner;

-- ---------------------------------------------------------------------------
-- 통화 한 건의 라벨. 대조 단계(코드)가 정한 대화 종류와 AI 결과 표시를 둔다.
--   - 사람이 정한 결과(outcome_source = human)는 덮어쓰지 않는다. AI 표시는 권장이고 확정은 영업사원이 한다.
--   - 대화가 성립한 통화에 처음 라벨을 붙일 때 차수를 매긴다: 문의의 round_count를 올리고 그 값을 통화의 round_no로 둔다.
--     문의 행을 잠그고 올리므로 같은 문의의 통화 둘이 함께 처리돼도 차수가 겹치지 않는다. 차수는 처리 순서를 따른다.
--   - 첫 대화면 문의 상태를 배정됨 → 진행 중으로 옮긴다(종결 상태는 건드리지 않는다).
-- 돌려주는 값: 통화의 차수(대화가 아니면 null).
create or replace function core.label_call(p_call_id uuid, p_class text, p_outcome text, p_source text)
returns int
language plpgsql as $$
declare
  v_lead  uuid;
  v_round int;
  v_start timestamptz;
begin
  if not app.is_system() then
    raise exception 'system context required' using errcode = '42501';
  end if;
  if p_source is not null and p_source not in ('jev', 'llm', 'rule') then
    raise exception 'label source must be jev, llm or rule' using errcode = '22023';
  end if;
  select k.lead_id, k.round_no, k.started_at into v_lead, v_round, v_start
  from core.call k where k.tenant_id = app.tenant_id() and k.id = p_call_id
  for update;
  if not found then
    return null;
  end if;

  update core.call k
     set conversation_class = p_class,
         outcome        = case when k.outcome_source = 'human' then k.outcome else p_outcome end,
         outcome_source = case when k.outcome_source = 'human' then k.outcome_source
                               when p_outcome is null then null else p_source end
   where k.tenant_id = app.tenant_id() and k.id = p_call_id;

  if p_class = 'conversation' and v_round is null then
    update core.lead l
       set round_count   = l.round_count + 1,
           status        = case when l.status = 'assigned' then 'in_progress' else l.status end,
           first_call_at = coalesce(l.first_call_at, v_start)
     where l.tenant_id = app.tenant_id() and l.id = v_lead
    returning l.round_count into v_round;
    update core.call set round_no = v_round where tenant_id = app.tenant_id() and id = p_call_id;
  end if;
  return case when p_class = 'conversation' then v_round end;
end $$;

-- ---------------------------------------------------------------------------
-- 모델 배치(50% 할인) 제출 기록. 다음 통화가 내일 이후인 짚을 포인트를 30분마다 모아 보낸다.
--   items  [{custom_id, call_id, lead_id, for_round}] — 식별자만. 요청 본문은 두지 않는다(같은 입력으로 다시 만들 수 있다).
create table ai.model_batch (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  task_key      text not null references platform.ai_task (key),
  provider      text not null,
  external_id   text not null check (external_id ~ '^[A-Za-z0-9_-]{1,100}$'),   -- 사업자가 준 배치 id
  items         jsonb not null check (jsonb_typeof(items) = 'array' and jsonb_array_length(items) > 0),
  status        text not null default 'submitted' check (status in ('submitted', 'collected', 'failed')),
  submitted_at  timestamptz not null default now(),
  collected_at  timestamptz,
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, provider, external_id),
  check ((status = 'collected') = (collected_at is not null))
);
create index model_batch_open on ai.model_batch (tenant_id, submitted_at) where status = 'submitted';

reset role;

-- 배치 기록: 워커가 쓰고 리더 이상이 본다(원가 확인).
call app.rls('ai.model_batch', '(select app.can_curate())', '(select app.is_system())');
