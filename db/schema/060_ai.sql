-- 060_ai.sql
-- AI 레이어의 기록: 모델 호출, 통화 분석, 판단, 관찰(라벨), 브리프, 사람의 수정, 정답 라벨, 보정값, 관리자 채팅.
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
  input_tokens       int,
  output_tokens      int,
  cached_tokens      int,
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

-- 통화 분석: 요약과 추출한 사실. 생성형 모델이 만든다.
create table ai.call_analysis (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  call_id            uuid not null,
  lead_id            uuid not null,
  transcript_id      uuid not null,
  is_current         boolean not null default true,
  prompt_version_id  uuid references platform.prompt_version (id),
  run_id             uuid,
  summary            text not null,              -- 상담 요약(핵심만)
  facts              jsonb not null default '{}',-- 필요, 예산, 시기, 결정권자, 비교 대상 등. 항목마다 근거 구간을 가진다.
  customer_questions jsonb not null default '[]',
  commitments        jsonb not null default '[]',-- 다음에 하기로 한 일, 고객이 말한 재연락 희망 시점
  edited_by          uuid,                       -- 영업사원이 요약을 고친 경우
  edited_at          timestamptz,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (tenant_id, edited_by)     references core.membership (tenant_id, id)
);
create unique index call_analysis_one_current on ai.call_analysis (tenant_id, call_id) where is_current;

-- 판단: 닫힌 질문 하나에 대한 답. 판단 모델(Jev), 생성형 모델, 사람, 규칙 중 누가 정했는지 남긴다.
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
  first_pass        jsonb,                   -- 상위 단계로 넘긴 경우 1차 결과(보정과 감사에 쓴다)
  run_id            uuid,
  is_current        boolean not null default true,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id) references core.lead (tenant_id, id),
  foreign key (question_key, question_version) references platform.question_def (key, version),
  check (confidence is null or confidence between 0 and 1)
);
create unique index judgment_one_current
  on ai.judgment (tenant_id, subject_type, subject_id, question_key, param_key) where is_current;
create index judgment_by_question on ai.judgment (tenant_id, question_key, created_at desc);
create index judgment_by_lead     on ai.judgment (tenant_id, lead_id) where lead_id is not null;

-- 라벨 1차 결과: 통화 한 건에 틀 질문(개념별, 플레이북 항목별)을 한꺼번에 던져 받은 확률 전체.
-- 항목마다 행을 만들면 통화당 수십 행이 되므로 통화당 한 행의 문서로 둔다.
-- 해당으로 받아들였거나 상위 단계로 넘긴 항목만 ai.judgment에 행을 만든다.
-- 기준값 보정에는 이 문서의 확률 분포와 정답 라벨을 함께 쓴다.
create table ai.label_pass (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  call_id           uuid not null,
  lead_id           uuid not null,
  transcript_id     uuid not null,
  question_key      text not null,
  question_version  int  not null,
  model_version     text not null,
  results           jsonb not null,          -- {"<param_key>": {"p": 0.03}, ...}
  run_id            uuid,
  is_current        boolean not null default true,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)       references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (question_key, question_version) references platform.question_def (key, version)
);
create unique index label_pass_one_current on ai.label_pass (tenant_id, call_id, question_key) where is_current;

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
  judgment_id   uuid,
  is_current    boolean not null default true,
  created_at    timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id)     references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id)     references core.lead (tenant_id, id),
  foreign key (tenant_id, concept_id)  references kb.concept (tenant_id, id),
  foreign key (tenant_id, transcript_id) references core.transcript (tenant_id, id),
  foreign key (tenant_id, judgment_id) references ai.judgment (tenant_id, id)
);
create unique index observation_one_current on ai.observation (tenant_id, call_id, concept_id) where is_current;
create index observation_by_concept on ai.observation (tenant_id, concept_id, created_at desc) where is_current;
create index observation_by_lead    on ai.observation (tenant_id, lead_id) where is_current;

-- 브리프: 통화 전에 영업사원이 보는 자료.
create table ai.brief (
  tenant_id            uuid not null references platform.tenant (id),
  id                   uuid not null default app.uuid_v7(),
  lead_id              uuid not null,
  round_no             int  not null,            -- 몇 차 통화를 위한 브리프인지
  kind                 text not null check (kind in ('quick', 'full')),
  status               text not null default 'generating' check (status in (
                         'generating', 'ready', 'blocked', 'stale', 'failed')),
  content              jsonb not null default '{}',  -- 고객 요약, 예상 관심사, 응대 제안, 예상 거절과 대응, 통화 목표
  sources              jsonb not null default '{}',  -- 쓴 근거: 교훈 id, 플레이북 구간, 유사 문의 통계
  playbook_version_id  uuid,
  prompt_version_id    uuid references platform.prompt_version (id),
  run_id               uuid,
  guard                jsonb not null default '{}',  -- 출력 점검 결과(근거 일치, 금지 표현, 개인정보)
  is_current           boolean not null default true,
  viewed_at            timestamptz,
  rep_rating           smallint check (rep_rating between 1 and 5),
  rep_feedback         text,
  created_at           timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)             references core.lead (tenant_id, id),
  foreign key (tenant_id, playbook_version_id) references kb.playbook_version (tenant_id, id)
);
create unique index brief_one_current on ai.brief (tenant_id, lead_id, round_no, kind) where is_current;

-- 사람의 수정. AI 결과를 사람이 고치면 여기에 남고, 정답 라벨의 재료가 된다.
create table ai.correction (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  target_type    text not null check (target_type in ('judgment', 'observation', 'call_analysis', 'follow_up', 'brief')),
  target_id      uuid not null,
  lead_id        uuid,
  field          text not null,
  before         jsonb,
  after          jsonb,
  membership_id  uuid not null,
  created_at     timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id)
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
call app.rls('ai.call_analysis',
  '(select app.sees_all_content()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)',
  '(select app.is_system()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)');

call app.rls('ai.judgment',
  '(select app.sees_all_content()) or ({t}.lead_id is not null and exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id))',
  '(select app.is_system()) or ({t}.decided_by = ''human'' and {t}.lead_id is not null and exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id))');

-- 라벨 1차 결과: 워커가 쓰고 리더 이상이 본다.
call app.rls('ai.label_pass',
  '(select app.can_curate())',
  '(select app.is_system())');

call app.rls('ai.observation',
  '(select app.sees_all_content()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)',
  '(select app.is_system()) or ({t}.source = ''human'' and exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id))');

call app.rls('ai.brief',
  '(select app.sees_all_content()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)',
  '(select app.is_system()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)');

call app.rls('ai.correction',
  '(select app.can_curate()) or membership_id = (select app.membership_id())',
  '(select app.sees_all_content()) or membership_id = (select app.membership_id())');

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
