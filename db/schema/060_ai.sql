-- 060_ai.sql
-- AI 레이어의 기록: 모델 호출, 통화 분석, 판단 문서와 판단, 관찰(라벨), 목록 밖 표현, 브리프, 사람의 수정,
-- 정답 라벨, 보정값, 관리자 채팅. 고객 카드는 110_customer_card.sql에 있다.
-- 원칙: AI가 만든 모든 값은 어떤 모델과 어떤 정의 버전으로 만들었는지 추적할 수 있어야 한다.

set role app_owner;

-- 모델 호출 한 건. 비용, 지연, 재현에 쓴다. 입력과 출력의 본문은 저장하지 않는다.
create table ai.run (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  created_at         timestamptz not null default now(),
  task_key           text not null references platform.ai_task (key),
  provider           text not null,            -- anthropic, typesafe, stt:<공급자>
  model              text not null,            -- 응답이 알려 준 실제 모델 버전
  prompt_version_id  uuid references platform.prompt_version (id),
  subject_type       text,
  subject_id         uuid,
  status             text not null check (status in ('ok', 'error', 'refused', 'timeout', 'skipped')),
  error_code         text,
  lane               text check (lane in ('active', 'canary', 'shadow')),
  stage_run_id       uuid,                     -- 파이프라인 단계에서 부른 것이면 그 단계 실행
  effort             text,                     -- 경로에 고정한 effort
  stop_reason        text,                     -- end_turn, max_tokens, refusal 등
  refusal_category   text,                     -- 거절이면 그 범주(stop_details.category)
  input_tokens       int,                      -- 캐시 밖의 입력
  output_tokens      int,                      -- 생각 토큰 포함
  cache_read_tokens  int,
  cache_write_5m_tokens int,
  cache_write_1h_tokens int,
  audio_seconds      int,
  cost_usd           numeric(12, 6),
  latency_ms         int,
  batch              boolean not null default false,
  request_hash       bytea,                    -- 같은 입력의 중복 호출을 찾는 용도
  primary key (tenant_id, id, created_at)
) partition by range (created_at);
create table ai.run_default partition of ai.run default;
create index run_by_subject on ai.run (tenant_id, subject_type, subject_id, created_at desc);
create index run_by_task    on ai.run (tenant_id, task_key, created_at desc);

-- 근거 구간 정리: [{from_seq, to_seq}] 가운데 전사본에 실제로 있는 구간만 순서대로 남긴다. 하나도 없으면 null.
-- AI가 만든 값은 근거 구간이 실재해야 저장한다(CLAUDE.md). 관찰, 통화 분석, 목록 밖 표현이 같은 규칙을 쓴다.
create or replace function ai.normalize_evidence(p_evidence jsonb, p_segment_count int) returns jsonb
language sql immutable parallel safe as $$
  select jsonb_agg(jsonb_build_object('from_seq', f, 'to_seq', t) order by f, t)
  from (
    select distinct core.jsonb_int(e -> 'from_seq') as f, core.jsonb_int(e -> 'to_seq') as t
    from jsonb_array_elements(case when jsonb_typeof(p_evidence) = 'array' then p_evidence else '[]' end) e
    where jsonb_typeof(e) = 'object'
  ) x
  where f >= 0 and t >= f and t < coalesce(p_segment_count, 0)
$$;

-- 통화 분석: 요약과 추출한 사실. 생성형 모델이 만든다.
--   facts          [{key, value, evidence}]. key는 고객사의 닫힌 사실 목록(core.custom_field_def.extract_from_calls)에 있어야 하고,
--                  value는 그 항목의 형식에 맞아야 하며, evidence는 전사본에 있는 구간이어야 한다. 아니면 버리고 drop_counts에 센다.
--   commitments    [{by, what, slot, evidence}]. by는 rep(우리가 한 약속) 또는 customer. slot은 그 일의 때(정규화 슬롯, 없으면 null).
--   callback_slot  고객이 말한 재연락 희망 시점(정규화 슬롯)과 근거. 날짜는 코드가 계산한다(core.resolve_slot).
--   situation      {text, evidence}. 지금 상황 한 줄(브리프 1칸). 80자에서 자른다.
--   strength       {text, evidence}. 영업사원이 잘한 것 한 줄(코칭). 없으면 null.
--   concept_candidates [{key, evidence}]. 이해 단계가 본 개념. 대조 단계가 전체 훑기와 합쳐 관찰을 만들고,
--                  사람의 수정과 비교해 개념별 정밀도를 보정하는 재료가 된다. key는 쓰는(active, dormant) 개념이어야 한다.
create table ai.call_analysis (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  call_id            uuid not null,
  lead_id            uuid not null,
  transcript_id      uuid not null,
  is_current         boolean not null default true,
  -- active: 화면, 카드, 일정이 읽는다. shadow: 경로표의 그림자 차선이 낸 것. 비교와 보정에만 쓰고 현재 분석이 될 수 없다.
  mode               text not null default 'active' check (mode in ('active', 'shadow')),
  prompt_version_id  uuid references platform.prompt_version (id),
  run_id             uuid,
  summary            text not null,              -- 상담 요약(핵심만)
  facts              jsonb not null default '[]' check (jsonb_typeof(facts) = 'array'),
  customer_questions jsonb not null default '[]',
  commitments        jsonb not null default '[]' check (jsonb_typeof(commitments) = 'array'),
  callback_slot      jsonb,                      -- {slot, evidence}
  situation          jsonb,                      -- {text, evidence}
  strength           jsonb,                      -- {text, evidence}
  concept_candidates jsonb not null default '[]' check (jsonb_typeof(concept_candidates) = 'array'),
  drop_counts        jsonb not null default '{}',-- 버린 항목 수: unknown_key, invalid_value, no_evidence, invalid_slot(트리거), code(파이프라인)
  edited_by          uuid,                       -- 영업사원이 요약을 고친 경우
  edited_at          timestamptz,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (tenant_id, edited_by)     references core.membership (tenant_id, id),
  check (mode = 'active' or not is_current)
);
create unique index call_analysis_one_current on ai.call_analysis (tenant_id, call_id) where is_current;
create index call_analysis_by_lead on ai.call_analysis (tenant_id, lead_id);

-- 저장 전에 닫힌 목록, 형식, 근거를 검사해 맞지 않는 항목을 버린다. 어떤 경로로 쓰든 같은 규칙이 걸린다.
create or replace function ai.call_analysis_normalize() returns trigger
language plpgsql as $$
declare
  v_segments int;
  v_facts    jsonb := '[]';
  v_commits  jsonb := '[]';
  v_unknown  int := 0;
  v_invalid  int := 0;
  v_noev     int := 0;
  v_badslot  int := 0;
  v_item     jsonb;
  v_def      record;
  v_value    jsonb;
  v_ev       jsonb;
  v_seen     text[] := '{}';
  v_cands    jsonb := '[]';
begin
  select t.segment_count into v_segments
  from core.transcript t where t.tenant_id = new.tenant_id and t.id = new.transcript_id;

  for v_item in select e from jsonb_array_elements(new.facts) e loop
    select d.dtype, d.options into v_def
    from core.custom_field_def d
    where d.tenant_id = new.tenant_id and d.key = v_item ->> 'key'
      and d.extract_from_calls and d.status = 'active';
    if not found or (v_item ->> 'key') = any (v_seen) then
      v_unknown := v_unknown + 1;
      continue;
    end if;
    v_value := core.normalize_field_value(v_def.dtype, v_def.options, v_item -> 'value');
    if v_value is null then
      v_invalid := v_invalid + 1;
      continue;
    end if;
    v_ev := ai.normalize_evidence(v_item -> 'evidence', v_segments);
    if v_ev is null then
      v_noev := v_noev + 1;
      continue;
    end if;
    v_seen := v_seen || (v_item ->> 'key');
    v_facts := v_facts || jsonb_build_array(jsonb_build_object('key', v_item ->> 'key', 'value', v_value, 'evidence', v_ev));
  end loop;
  new.facts := coalesce((select jsonb_agg(e order by e ->> 'key') from jsonb_array_elements(v_facts) e), '[]');

  for v_item in select e from jsonb_array_elements(new.commitments) e loop
    v_ev := ai.normalize_evidence(v_item -> 'evidence', v_segments);
    if v_ev is null or coalesce(btrim(v_item ->> 'what'), '') = '' then
      v_noev := v_noev + 1;
      continue;
    end if;
    if coalesce(v_item ->> 'by', '') not in ('rep', 'customer') then
      v_invalid := v_invalid + 1;
      continue;
    end if;
    if coalesce(jsonb_typeof(v_item -> 'slot'), 'null') <> 'null' and not core.slot_is_valid(v_item -> 'slot') then
      v_badslot := v_badslot + 1;
      continue;
    end if;
    v_commits := v_commits || jsonb_build_array(jsonb_build_object(
      'by', v_item ->> 'by',
      'what', left(btrim(v_item ->> 'what'), 200),
      'slot', coalesce(v_item -> 'slot', 'null'::jsonb),
      'evidence', v_ev));
  end loop;
  new.commitments := v_commits;

  if new.callback_slot is not null then
    v_ev := ai.normalize_evidence(new.callback_slot -> 'evidence', v_segments);
    if not core.slot_is_valid(new.callback_slot -> 'slot') then
      v_badslot := v_badslot + 1;
      new.callback_slot := null;
    elsif v_ev is null then
      v_noev := v_noev + 1;
      new.callback_slot := null;
    else
      new.callback_slot := jsonb_build_object('slot', new.callback_slot -> 'slot', 'evidence', v_ev);
    end if;
  end if;

  -- 한 줄짜리 글(상황, 잘한 것): 근거가 없으면 버린다.
  if new.situation is not null then
    v_ev := ai.normalize_evidence(new.situation -> 'evidence', v_segments);
    if v_ev is null or coalesce(btrim(new.situation ->> 'text'), '') = '' then
      v_noev := v_noev + 1;
      new.situation := null;
    else
      new.situation := jsonb_build_object('text', left(btrim(new.situation ->> 'text'), 80), 'evidence', v_ev);
    end if;
  end if;
  if new.strength is not null then
    v_ev := ai.normalize_evidence(new.strength -> 'evidence', v_segments);
    if v_ev is null or coalesce(btrim(new.strength ->> 'text'), '') = '' then
      v_noev := v_noev + 1;
      new.strength := null;
    else
      new.strength := jsonb_build_object('text', left(btrim(new.strength ->> 'text'), 80), 'evidence', v_ev);
    end if;
  end if;

  v_seen := '{}';
  for v_item in select e from jsonb_array_elements(new.concept_candidates) e loop
    if not exists (select 1 from kb.concept c
                   where c.tenant_id = new.tenant_id and c.key = v_item ->> 'key' and c.status in ('active', 'dormant'))
       or (v_item ->> 'key') = any (v_seen) then
      v_unknown := v_unknown + 1;
      continue;
    end if;
    v_ev := ai.normalize_evidence(v_item -> 'evidence', v_segments);
    if v_ev is null then
      v_noev := v_noev + 1;
      continue;
    end if;
    v_seen := v_seen || (v_item ->> 'key');
    v_cands := v_cands || jsonb_build_array(jsonb_build_object('key', v_item ->> 'key', 'evidence', v_ev));
  end loop;
  new.concept_candidates := coalesce((select jsonb_agg(e order by e ->> 'key') from jsonb_array_elements(v_cands) e), '[]');

  -- 코드(파이프라인의 대조)가 먼저 버린 수는 code 아래에 두고 지키며, 이 트리거가 버린 수를 그 옆에 둔다.
  new.drop_counts := jsonb_strip_nulls(jsonb_build_object(
    'unknown_key',   nullif(v_unknown, 0),
    'invalid_value', nullif(v_invalid, 0),
    'no_evidence',   nullif(v_noev, 0),
    'invalid_slot',  nullif(v_badslot, 0),
    'code',          case when jsonb_typeof(new.drop_counts -> 'code') = 'object' then new.drop_counts -> 'code' end));
  return new;
end $$;
create trigger call_analysis_normalize
  before insert or update of facts, commitments, callback_slot, situation, strength, concept_candidates on ai.call_analysis
  for each row execute function ai.call_analysis_normalize();

-- 통화 판단 문서: Jev 요청 한 건(판단 묶음 하나)의 답 전체. 통화 한 건에 고정 질문과 개념별 틀 질문을 한꺼번에 던진다.
-- 항목마다 행을 만들면 통화당 약 18행이 되므로 요청당 한 행으로 둔다(docs/design/07-build-decisions.md 2.1).
--   results  {"<question_key>": {"answer": <값>, "p": <확률 또는 선택지별 확률>},
--             "<틀 question_key>": {"<param_key>": {"p": <확률>}, ...}}
-- 기준값 이상으로 받은 1차 결과의 최종값은 core.call의 칸과 ai.observation으로 가고, 상위 단계로 넘긴 항목만 ai.judgment에 행이 생긴다.
-- 그림자 묶음(mode = shadow)의 결과는 비교와 보정에만 쓰고 화면이나 통계에는 쓰지 않는다.
create table ai.judge_pass (
  tenant_id        uuid not null references platform.tenant (id),
  id               uuid not null default app.uuid_v7(),
  call_id          uuid not null,
  lead_id          uuid not null,
  transcript_id    uuid not null,
  question_set_id  uuid not null references platform.question_set (id),
  mode             text not null default 'active' check (mode in ('active', 'shadow')),
  model_version    text not null,                -- 응답이 알려 준 실제 모델 버전
  -- jev: 판단 모델이 답했다. llm: 판단 모델이 실패해 같은 질문을 생성형 모델(대체 과제 call.*_fallback)이 답했다.
  source           text not null default 'jev' check (source in ('jev', 'llm')),
  results          jsonb not null check (jsonb_typeof(results) = 'object'),
  run_id           uuid,
  is_current       boolean not null default true,
  created_at       timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id)
);
-- 같은 전사본에 같은 묶음(같은 질문 버전, 같은 모델)이면 같은 요청이다. 다시 부르지 않는다.
create unique index judge_pass_dedupe on ai.judge_pass (tenant_id, transcript_id, question_set_id);
create unique index judge_pass_one_current on ai.judge_pass (tenant_id, call_id) where is_current and mode = 'active';
create index judge_pass_by_lead on ai.judge_pass (tenant_id, lead_id);

-- 판단: 닫힌 질문 하나에 대한 답. 판단 모델(Jev), 생성형 모델, 사람, 규칙 중 누가 정했는지 남긴다.
-- 통화의 1차 판단은 ai.judge_pass에 있고, 여기에는 다음만 둔다:
--   상위 단계로 넘긴 통화 판단(judge_pass_id로 1차 문서를 가리킨다), 사람의 판단, 통화가 아닌 대상의 판단(문의 우선순위 등).
create table ai.judgment (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  subject_type      text not null check (subject_type in (
                      'lead', 'call', 'transcript', 'brief', 'follow_up', 'proposal', 'chat_answer')),
  subject_id        uuid not null,
  lead_id           uuid,                    -- 문의에 딸린 판단이면 채운다(열람 범위 판정용)
  question_key      text not null,
  question_version  int  not null,
  param_key         text not null default '',-- 틀 질문이면 어느 항목에 대한 판단인지(개념 key, 플레이북 항목 key). 아니면 빈 값
  answer            jsonb not null,          -- noul: true/false, choice: 선택지, score: 단계
  probabilities     jsonb,
  confidence        real,
  decided_by        text not null check (decided_by in ('jev', 'llm', 'human', 'rule')),
  model_version     text,
  threshold_used    real,
  escalated         boolean not null default false,
  escalation_reason text check (escalation_reason in (
                      'low_confidence', 'high_risk', 'invalid_output', 'input_too_long',
                      'disagreement', 'suspicious_input', 'sampled_audit')),
  judge_pass_id     uuid,                    -- 통화 판단을 상위 단계로 넘긴 경우 그 1차 문서
  first_pass        jsonb,                   -- 통화가 아닌 대상을 상위 단계로 넘긴 경우 1차 결과
  run_id            uuid,
  is_current        boolean not null default true,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id) references core.lead (tenant_id, id),
  foreign key (tenant_id, judge_pass_id) references ai.judge_pass (tenant_id, id),
  foreign key (question_key, question_version) references platform.question_def (key, version),
  check (confidence is null or confidence between 0 and 1),
  -- 통화의 Jev 1차 판단은 문서에만 둔다. 여기에 항목마다 행을 만들지 않는다.
  constraint judgment_call_jev_in_pass check (subject_type <> 'call' or decided_by <> 'jev'),
  constraint judgment_pass_is_call     check (judge_pass_id is null or subject_type = 'call')
);
create unique index judgment_one_current
  on ai.judgment (tenant_id, subject_type, subject_id, question_key, param_key) where is_current;
create index judgment_by_question on ai.judgment (tenant_id, question_key, created_at desc);
create index judgment_by_lead     on ai.judgment (tenant_id, lead_id) where lead_id is not null;

-- 관찰(라벨): 통화에서 어떤 개념이 나타났는지와 그 근거 위치.
create table ai.observation (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  call_id       uuid not null,
  lead_id       uuid not null,
  concept_id    uuid not null,
  transcript_id uuid not null,                 -- 근거 구간 번호가 가리키는 전사 버전
  evidence      jsonb not null default '[]',   -- [{from_seq, to_seq}] 전사 구간. 인용문은 저장하지 않는다.
  confidence    real,
  source        text not null check (source in ('jev', 'llm', 'human')),
  judge_pass_id uuid,                          -- Jev 1차 문서에서 받아들인 관찰이면 그 문서
  judgment_id   uuid,                          -- 상위 단계나 사람이 정한 관찰이면 그 판단
  is_current    boolean not null default true,
  created_at    timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)     references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)     references core.lead (tenant_id, id),
  foreign key (tenant_id, concept_id)  references kb.concept (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (tenant_id, judge_pass_id) references ai.judge_pass (tenant_id, id),
  foreign key (tenant_id, judgment_id) references ai.judgment (tenant_id, id),
  check (source <> 'jev' or judge_pass_id is not null)
);
create unique index observation_one_current on ai.observation (tenant_id, call_id, concept_id) where is_current;
create index observation_by_concept on ai.observation (tenant_id, concept_id, created_at desc) where is_current;
-- 문의별 조회는 is_current 조건 없이도 오므로 부분 색인이 아니라 전체 색인이다(07 문서 2.2의 25ms 사례).
create index observation_by_lead    on ai.observation (tenant_id, lead_id);

-- 개념 목록에 없는 표현: 추출 단계가 "목록에 없지만 반복될 만한 것"으로 낸 짧은 이름. 개념 후보를 찾는 재료다.
-- phrase는 가린 전사본에서 모델이 붙인 이름이고 인용문이 아니다. 주간 묶기(cluster_key)는 개선 루프가 채운다.
create table ai.concept_mention (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  call_id        uuid not null,
  lead_id        uuid not null,
  transcript_id  uuid not null,
  ctype          text not null check (ctype in (
                   'objection', 'need', 'buying_signal', 'persona', 'topic', 'competitor', 'talk_track', 'outcome_reason')),
  phrase         text not null check (char_length(phrase) between 1 and 60),
  evidence       jsonb not null check (jsonb_typeof(evidence) = 'array' and jsonb_array_length(evidence) > 0),
  cluster_key    text,
  run_id         uuid,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id)
);
create index concept_mention_recent on ai.concept_mention (tenant_id, ctype, created_at desc);

-- 고객 카드: 연락처당 한 장. 원천(양식 값, 통화 분석, 관찰, 사람의 수정)에서 매번 전체를 다시 계산한다.
-- 같은 원천이면 같은 카드다. 내용 해시가 같으면 갱신하지 않는다. 계산은 ai.build_customer_card(110_customer_card.sql).
-- 재문의는 같은 연락처이므로 카드가 저절로 이어진다. 새 담당자는 이전 문의의 통화는 못 보지만 카드는 본다
-- (고객사 안에서의 요약 공개, docs/adr/0008-judge-pass-and-customer-card.md).
create table ai.customer_card (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  contact_id    uuid not null,
  card          jsonb not null,
  content_hash  bytea not null,          -- sha256(card::text)
  version       int  not null default 1, -- 내용이 바뀔 때마다 1씩 오른다
  built_at      timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, contact_id),
  foreign key (tenant_id, contact_id) references core.contact (tenant_id, id)
);

-- 브리프(ai.brief)는 결정 기록과 짚을 포인트를 가리키므로 150_brief_points.sql에 있다.

-- 사람의 수정. AI 결과를 사람이 고치면 여기에 남고, 정답 라벨의 재료가 된다.
create table ai.correction (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  target_type    text not null check (target_type in ('judgment', 'observation', 'call_analysis', 'follow_up', 'brief', 'card_fact')),
  target_id      uuid not null,                -- card_fact이면 연락처 id
  lead_id        uuid,                         -- 어느 문의를 보며 고쳤는지. card_fact에는 반드시 있다(문의 범위 사실이 어느 문의의 것인지)
  field          text not null,                -- card_fact이면 사실 키
  before         jsonb,
  after          jsonb,
  membership_id  uuid not null,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id),
  check (target_type <> 'card_fact' or lead_id is not null)
);
create index correction_by_target on ai.correction (tenant_id, target_type, target_id);

-- 정답 라벨. 보정용과 시험용을 처음부터 나눠 둔다.
-- 한 대상의 한 질문에 대한 라벨은 하나뿐이고, 보정용과 시험용 중 한쪽에만 속한다.
-- 같은 대상이 양쪽에 다 들어가면 기준값을 맞춘 데이터로 성능을 재게 되므로 고유 제약에 split을 넣지 않는다.
create table ai.gold_label (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  question_key   text not null,
  param_key      text not null default '',     -- 틀 질문이면 어느 항목의 정답인지
  subject_type   text not null,
  subject_id     uuid not null,
  label          jsonb not null,
  source         text not null check (source in ('correction', 'review', 'import')),
  split          text not null check (split in ('calibration', 'test')),
  labeled_by     uuid,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, question_key, param_key, subject_type, subject_id),
  foreign key (tenant_id, labeled_by) references core.membership (tenant_id, id)
);

-- 보정값: 질문과 모델 버전마다 "이 확신도 이상이면 그대로 받는다"는 기준.
create table ai.calibration (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  question_key      text not null,
  question_version  int  not null,
  model_version     text not null,
  param_key         text not null default '',  -- 빈 값이면 틀 질문 전체에 대한 기준값. 항목별 라벨이 충분하면 항목별로 둔다.
  accept_threshold  real not null check (accept_threshold between 0.5 and 1),
  sample_n          int  not null,
  accuracy_accepted real,          -- 기준 이상으로 받은 것의 정확도
  escalation_rate   real,
  ece               real,          -- 보정 오차
  active            boolean not null default false,
  computed_at       timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (question_key, question_version) references platform.question_def (key, version)
);
create unique index calibration_one_active
  on ai.calibration (tenant_id, question_key, question_version, model_version, param_key) where active;

-- 관리자 AI 채팅.
create table ai.chat_session (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  membership_id  uuid not null,
  title          text,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id)
);

create table ai.chat_message (
  tenant_id    uuid not null references platform.tenant (id),
  id           uuid not null default app.uuid_v7(),
  session_id   uuid not null,
  role         text not null check (role in ('user', 'assistant')),
  content      jsonb not null,
  queries      jsonb not null default '[]',   -- 실행한 조회문과 행 수(답의 근거)
  run_id       uuid,
  created_at   timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, session_id) references ai.chat_session (tenant_id, id) on delete cascade
);
create index chat_message_by_session on ai.chat_message (tenant_id, session_id, created_at);

-- ---------------------------------------------------------------------------
-- 권한
-- ---------------------------------------------------------------------------

-- 모델 호출 기록: 워커가 쓰고 리더 이상이 본다. 추가만 가능.
alter table ai.run enable row level security;
alter table ai.run force row level security;
create policy tenant_insert on ai.run for insert
  with check (tenant_id = (select app.tenant_id()));
create policy tenant_select on ai.run for select
  using (tenant_id = (select app.tenant_id()) and (select app.can_curate()));
grant select, insert on ai.run to app_rw;

-- 문의에 딸린 AI 결과: 보이는 문의의 것만 읽는다. 쓰기는 워커, 일부는 사람의 수정.
-- 통화 분석: 보이는 문의의 active 분석을 읽는다(그림자는 리더 이상). 영업사원은 보이는 문의의 요약을 고칠 수 있다.
call app.rls('ai.call_analysis',
  '(select app.sees_all_content()) or ({t}.mode = ''active'' and exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id))',
  '(select app.is_system()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)');

call app.rls_by_lead('ai.judgment', '(select app.is_system()) or ({t}.decided_by = ''human'' and {visible})');

-- 판단 문서: 워커가 쓰고 리더 이상이 본다(보정과 감사). 영업사원은 그 결과가 반영된 통화 칸과 관찰을 본다.
call app.rls('ai.judge_pass',
  '(select app.can_curate())',
  '(select app.is_system())');

call app.rls_by_lead('ai.observation', '(select app.is_system()) or ({t}.source = ''human'' and {visible})');

-- 목록 밖 표현: 워커가 쓰고 리더 이상이 본다(개념 후보 검토).
call app.rls('ai.concept_mention',
  '(select app.can_curate())',
  '(select app.is_system())');

-- 고객 카드: 보이는 문의가 하나라도 있는 연락처의 카드를 읽는다. 쓰기는 워커만(원천에서 다시 계산).
call app.rls_by_contact('ai.customer_card', '(select app.is_system())');

-- 사람의 수정: 본인이 고친 것은 본인이 본다. 영업사원은 보이는 문의에 대해서만 고칠 수 있고,
-- 카드 사실은 그 문의의 연락처에 대해서만 고칠 수 있다(다른 연락처의 카드를 오염시키지 못한다).
call app.rls('ai.correction',
  '(select app.can_curate()) or membership_id = (select app.membership_id())',
  '(select app.sees_all_content()) or (membership_id = (select app.membership_id()) and exists (
     select 1 from core.lead l
     where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id
       and ({t}.target_type <> ''card_fact'' or l.contact_id = {t}.target_id)))');

-- 정답 라벨과 보정값: 리더 이상과 워커.
call app.rls_tenant_restricted('ai.gold_label',  '(select app.can_curate())');
call app.rls_tenant_restricted('ai.calibration', '(select app.can_curate())');

-- 채팅: 관리자 본인의 대화만.
call app.rls('ai.chat_session',
  '(select app.can_curate()) and (membership_id = (select app.membership_id()) or (select app.is_system()))',
  '(select app.can_curate()) and (membership_id = (select app.membership_id()) or (select app.is_system()))');
call app.rls('ai.chat_message',
  '(select app.can_curate()) and exists (select 1 from ai.chat_session s where s.tenant_id = {t}.tenant_id and s.id = {t}.session_id)',
  '(select app.can_curate()) and exists (select 1 from ai.chat_session s where s.tenant_id = {t}.tenant_id and s.id = {t}.session_id)');

reset role;
