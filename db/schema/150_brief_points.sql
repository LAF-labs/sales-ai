-- 150_brief_points.sql
-- 짚을 포인트(Opus), 확인 카드(대조 단계), 브리프(계획 + 템플릿), 브리프의 도움 됨 표시.
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 3장(대조, 짚을 포인트), 4장(브리프)

set role app_owner;

-- ---------------------------------------------------------------------------
-- 짚을 포인트: 다음 통화에서 짚을 것 1~3개. 연결 통화 하나를 읽고 다음 차수를 위해 만든다.
--   points  [{title, why, opener, concept_key, evidence}]
--           title 40자, why 120자, opener 80자에서 자른다. evidence는 전사본에 있는 구간이어야 하고 없으면 버린다.
--           concept_key는 쓰는(active) 개념이어야 한다. 아니면 null로 두고 포인트는 남긴다(쉬는 개념은 코드가 무시한다).
--           셋을 넘으면 앞의 셋만 남긴다.
-- 포인트는 시점, 순위, 배정을 바꾸지 못한다. 이 테이블을 읽는 곳은 브리프뿐이다.
create table ai.next_point (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  lead_id            uuid not null,
  call_id            uuid not null,                 -- 읽은 통화
  transcript_id      uuid not null,                 -- 근거 번호가 가리키는 전사 버전
  for_round          int  not null check (for_round >= 2),
  mode               text not null default 'active' check (mode in ('active', 'shadow')),
  lane               text not null check (lane in ('realtime', 'batch')),
  stage_run_id       uuid not null,
  prompt_version_id  uuid not null references platform.prompt_version (id),
  model_version      text not null,                 -- 응답이 알려 준 모델
  points             jsonb not null check (jsonb_typeof(points) = 'array'),
  drop_counts        jsonb not null default '{}',
  is_current         boolean not null default true,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (tenant_id, stage_run_id)  references ai.stage_run (tenant_id, id)
);
create unique index next_point_one_current on ai.next_point (tenant_id, lead_id, for_round) where is_current and mode = 'active';
create index next_point_by_call on ai.next_point (tenant_id, call_id);

create or replace function ai.next_point_normalize() returns trigger
language plpgsql as $$
declare
  v_segments int;
  v_item     jsonb;
  v_ev       jsonb;
  v_concept  text;
  v_out      jsonb := '[]';
  v_noev     int := 0;
  v_unknown  int := 0;
  v_over     int := 0;
begin
  select t.segment_count into v_segments
  from core.transcript t where t.tenant_id = new.tenant_id and t.id = new.transcript_id;

  for v_item in select e from jsonb_array_elements(new.points) e loop
    v_ev := ai.normalize_evidence(v_item -> 'evidence', v_segments);
    if v_ev is null or coalesce(btrim(v_item ->> 'title'), '') = '' or coalesce(btrim(v_item ->> 'opener'), '') = '' then
      v_noev := v_noev + 1;
      continue;
    end if;
    if jsonb_array_length(v_out) >= 3 then
      v_over := v_over + 1;
      continue;
    end if;
    v_concept := v_item ->> 'concept_key';
    if v_concept is not null and not exists (
         select 1 from kb.concept c where c.tenant_id = new.tenant_id and c.key = v_concept and c.status = 'active') then
      v_unknown := v_unknown + 1;
      v_concept := null;
    end if;
    v_out := v_out || jsonb_build_array(jsonb_build_object(
      'title',       left(btrim(v_item ->> 'title'), 40),
      'why',         left(btrim(coalesce(v_item ->> 'why', '')), 120),
      'opener',      left(btrim(v_item ->> 'opener'), 80),
      'concept_key', v_concept,
      'evidence',    v_ev));
  end loop;
  new.points := v_out;
  new.drop_counts := jsonb_strip_nulls(jsonb_build_object(
    'no_evidence', nullif(v_noev, 0), 'unknown_concept', nullif(v_unknown, 0), 'over_limit', nullif(v_over, 0)));
  return new;
end $$;
create trigger next_point_normalize before insert or update of points on ai.next_point
  for each row execute function ai.next_point_normalize();

-- ---------------------------------------------------------------------------
-- 확인 카드: 대조 단계가 애매한 것만 영업사원에게 묻는다. 통화당 최대 2장(rank 1, 2).
--   kind      decision(재통화 요청, 연락 거부, 구매 의사, 거절, 다른 사람), callback_time(재통화 시점), number(금액, 날짜)
--   proposed  제안값. decision은 null, callback_time은 정규화 슬롯, number는 {fact_key, value}
-- 답은 사람만 한다. 확정의 효과(일정, 연락 거부, 사실)는 API가 그 사람의 컨텍스트로 반영한다.
create table ai.confirmation_card (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  call_id       uuid not null,
  lead_id       uuid not null,
  rank          smallint not null check (rank between 1 and 2),
  kind          text not null check (kind in ('decision', 'callback_time', 'number')),
  item_key      text not null check (item_key ~ '^[a-z][a-z0-9_.]{0,60}$'),
  probability   real check (probability between 0 and 1),
  proposed      jsonb,
  evidence      jsonb not null check (jsonb_typeof(evidence) = 'array' and jsonb_array_length(evidence) > 0),
  decision_id   uuid,                                  -- 카드를 고른 대조 결정
  status        text not null default 'open' check (status in ('open', 'confirmed', 'rejected', 'expired')),
  answered_by   uuid,
  answered_at   timestamptz,
  created_at    timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, call_id, rank),
  unique (tenant_id, call_id, kind, item_key),
  foreign key (tenant_id, call_id)     references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)     references core.lead (tenant_id, id),
  foreign key (tenant_id, decision_id) references ai.decision (tenant_id, id),
  foreign key (tenant_id, answered_by) references core.membership (tenant_id, id),
  check ((status in ('confirmed', 'rejected')) = (answered_by is not null and answered_at is not null)),
  check (kind <> 'decision' or item_key in ('callback_requested', 'dnc_requested', 'purchase_intent', 'declined', 'other_person'))
);
create index confirmation_card_open on ai.confirmation_card (tenant_id, lead_id) where status = 'open';

-- 카드는 시스템만 만든다. 답은 열린 카드에 그 사람이 직접 한다(대신 답할 수 없다). 시스템은 만료만 할 수 있다.
-- 답할 때 바뀌는 것은 상태와 답한 사람, 시각뿐이다.
create or replace function ai.confirmation_card_guard() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    if not app.is_system() then
      raise exception 'only the pipeline creates confirmation cards' using errcode = '42501';
    end if;
    if new.status <> 'open' then
      raise exception 'a new confirmation card must be open' using errcode = 'check_violation';
    end if;
    return new;
  end if;
  if (new.call_id, new.lead_id, new.rank, new.kind, new.item_key, new.probability, new.proposed, new.evidence, new.decision_id)
     is distinct from
     (old.call_id, old.lead_id, old.rank, old.kind, old.item_key, old.probability, old.proposed, old.evidence, old.decision_id) then
    raise exception 'confirmation card content is immutable' using errcode = 'check_violation';
  end if;
  if old.status <> 'open' and new.status is distinct from old.status then
    raise exception 'confirmation card already %', old.status using errcode = 'check_violation';
  end if;
  if new.status in ('confirmed', 'rejected') and new.status is distinct from old.status then
    if app.is_system() or new.answered_by is distinct from app.membership_id() then
      raise exception 'confirmation cards are answered by the person, as themselves' using errcode = '42501';
    end if;
  elsif new.status = 'expired' and old.status = 'open' and not app.is_system() then
    raise exception 'only the pipeline expires confirmation cards' using errcode = '42501';
  end if;
  return new;
end $$;
create trigger confirmation_card_guard before insert or update on ai.confirmation_card
  for each row execute function ai.confirmation_card_guard();

-- ---------------------------------------------------------------------------
-- 브리프: 통화 전에 영업사원이 보는 자료. 모델이 쓰지 않는다. 계획(코드)과 템플릿이 만들고, 다음 통화면 포인트를 맨 위에 둔다.
--   content  {"cells": [{"slot": "situation", "text": "...", "src": [{"type": "call_analysis", "id": "..."}]}, ...],
--             "points": [...], "coaching": {"missed": {...}, "strength": {...}}}
--            칸마다 출처가 하나 이상 있어야 한다(출처 없는 문장은 만들 수 없다).
-- 보여 준 그대로 저장한다. 같은 입력(input_hash)이면 같은 브리프다.
create table ai.brief (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  lead_id            uuid not null,
  round_no           int  not null check (round_no >= 1),
  kind               text not null check (kind in ('first', 'followup')),
  status             text not null default 'ready' check (status in ('ready', 'blocked', 'stale')),
  template_version   int  not null check (template_version > 0),
  content            jsonb not null check (
                       jsonb_typeof(content) = 'object'
                       and jsonb_typeof(content -> 'cells') = 'array'
                       and not jsonb_path_exists(content, '$.cells[*] ? (!exists(@.src[0]) || !exists(@.text))')),
  input_hash         bytea not null check (length(input_hash) = 32),
  plan_decision_id   uuid,
  points_id          uuid,
  control_arm        boolean not null default false,   -- 포인트 대조군: 포인트 없이 보여 준다
  is_current         boolean not null default true,
  viewed_at          timestamptz,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, id, lead_id),
  unique (tenant_id, lead_id, round_no, input_hash),
  foreign key (tenant_id, lead_id)          references core.lead (tenant_id, id),
  foreign key (tenant_id, plan_decision_id) references ai.decision (tenant_id, id),
  foreign key (tenant_id, points_id)        references ai.next_point (tenant_id, id),
  check ((kind = 'first') = (round_no = 1)),
  check (kind = 'followup' or points_id is null),
  check (not control_arm or points_id is null)
);
create unique index brief_one_current on ai.brief (tenant_id, lead_id, round_no) where is_current;

-- 도움 됨 표시: 칸과 포인트 단위. 한 사람이 한 자리에 하나.
create table ai.brief_feedback (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  brief_id       uuid not null,
  lead_id        uuid not null,
  membership_id  uuid not null,
  target         text not null check (target ~ '^(cell:[a-z_]{1,30}|point:[1-3]|coaching:(missed|strength))$'),
  helpful        boolean not null,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, brief_id, membership_id, target),
  foreign key (tenant_id, brief_id, lead_id) references ai.brief (tenant_id, id, lead_id),
  foreign key (tenant_id, lead_id)           references core.lead (tenant_id, id),
  foreign key (tenant_id, membership_id)     references core.membership (tenant_id, id)
);

-- 짚을 포인트를 만들 platform 과제(130에서 등록)와 같은 과제 키를 쓴다: call.points

reset role;

-- 포인트: 보이는 문의의 active 포인트만 읽는다(그림자는 리더 이상). 쓰기는 워커만.
call app.rls('ai.next_point',
  '(select app.sees_all_content()) or ({t}.mode = ''active'' and exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id))',
  '(select app.is_system())');
-- 확인 카드: 보이는 문의의 카드를 읽고 답한다. 만들기는 워커만(트리거가 검사).
call app.rls_by_lead('ai.confirmation_card', '(select app.is_system()) or {visible}');
-- 브리프: 보이는 문의의 것을 읽고, 여는 사람의 컨텍스트로 저장한다(템플릿이라 모델 호출이 없다).
call app.rls_by_lead('ai.brief', '(select app.is_system()) or {visible}');
-- 도움 됨: 본인 것만 쓴다.
call app.rls_by_lead('ai.brief_feedback', '{visible} and {t}.membership_id = (select app.membership_id())');

revoke execute on function ai.next_point_normalize(), ai.confirmation_card_guard() from public;
