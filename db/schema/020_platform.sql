-- 020_platform.sql
-- 고객사에 속하지 않는 데이터: 운영 파트너, 고객사, 사용자 계정, 운영자 접근 권한,
-- 업종 기본 지식, AI 작업 정의(프롬프트와 판단 질문), 사용량.
-- 이 스키마에는 고객의 대화 내용이나 개인정보를 두지 않는다(사용자 계정 정보 제외).

set role app_owner;

create table platform.partner (
  id          uuid primary key default app.uuid_v7(),
  name        text not null,
  status      text not null default 'active' check (status in ('active', 'suspended')),
  created_at  timestamptz not null default now()
);

create table platform.tenant (
  id                 uuid primary key default app.uuid_v7(),
  partner_id         uuid references platform.partner (id),
  slug               text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{1,48}$'),
  name               text not null,
  status             text not null default 'provisioning'
                     check (status in ('provisioning', 'active', 'suspended', 'offboarding', 'deleted')),
  cell               text not null default 'shared-1',   -- 이 고객사가 놓인 DB 묶음. 대형 고객은 전용 셀로 옮긴다.
  industry_pack_key  text,
  ai_channel         text not null default 'standard'     -- 모델 경로표(platform.prompt_route)의 채널. 요금제별 AI 구성
                     check (ai_channel ~ '^[a-z][a-z0-9_]{0,30}$'),
  timezone           text not null default 'Asia/Seoul',
  locale             text not null default 'ko-KR',
  data_key_ref       text,                                -- 고객사 전용 암호화 키(KMS로 감싼 키)의 참조
  settings           jsonb not null default '{}',    -- stats.shrink_m(기본 20), worklist.new_lead_sla(기본 '5 minutes'), holiday_country(기본 'KR')
  transcript_retention_days int not null default 365   -- 이 기간이 지난 전사 본문은 야간 작업이 지운다(요약과 관찰은 남는다)
                     check (transcript_retention_days between 1 and 3650),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  offboarded_at      timestamptz
);
create trigger tenant_touch before update on platform.tenant
  for each row execute function app.touch_updated_at();

-- API 역할은 자기 고객사 한 줄만 본다. 고객사 목록은 운영 콘솔 역할만 본다.
alter table platform.tenant enable row level security;
alter table platform.tenant force row level security;
create policy tenant_self on platform.tenant for select to app_rw
  using (id = (select app.tenant_id()));
create policy tenant_console on platform.tenant for all to app_platform
  using (true) with check (true);

-- 로그인 주체. 한 사람이 여러 고객사에 속할 수 있다(운영자).
create table platform.user_account (
  id            uuid primary key default app.uuid_v7(),
  auth_subject  text not null unique,     -- 인증 제공자가 준 식별자
  email         text,
  display_name  text not null,
  status        text not null default 'active' check (status in ('active', 'disabled')),
  created_at    timestamptz not null default now()
);
create unique index user_account_email_uq on platform.user_account (lower(email)) where email is not null;

-- 사용자가 속한 고객사 목록. core.membership에서 트리거로 맞춘다(로그인 때 고객사를 고르는 용도).
create table platform.user_tenant (
  user_id        uuid not null references platform.user_account (id),
  tenant_id      uuid not null references platform.tenant (id),
  membership_id  uuid not null,
  role           text not null,
  active         boolean not null default true,
  primary key (user_id, tenant_id)
);

create table platform.partner_member (
  partner_id  uuid not null references platform.partner (id),
  user_id     uuid not null references platform.user_account (id),
  role        text not null check (role in ('partner_admin', 'partner_operator')),
  created_at  timestamptz not null default now(),
  primary key (partner_id, user_id)
);

-- 운영자가 특정 고객사에 들어가는 권한. 사유와 만료가 반드시 있고, 범위로 대화 내용 열람 여부를 가른다.
create table platform.operator_grant (
  id          uuid primary key default app.uuid_v7(),
  tenant_id   uuid not null references platform.tenant (id),
  user_id     uuid not null references platform.user_account (id),
  scope       text not null check (scope in ('config', 'full')),  -- config: 설정만, full: 대화 내용 포함
  reason      text not null,
  granted_by  uuid not null references platform.user_account (id),
  expires_at  timestamptz not null,
  revoked_at  timestamptz,
  created_at  timestamptz not null default now(),
  check (expires_at > created_at)
);
create index operator_grant_lookup on platform.operator_grant (user_id, tenant_id) where revoked_at is null;

-- 업종별 기본 지식 묶음. 라프가 직접 작성하며 고객사 데이터에서 만들지 않는다.
create table platform.industry_pack (
  key         text not null,
  version     int  not null,
  title       text not null,
  content     jsonb not null,   -- 기본 개념(거절 유형 등), 기본 플레이북, 기본 재통화 정책
  status      text not null default 'draft' check (status in ('draft', 'active', 'retired')),
  created_at  timestamptz not null default now(),
  primary key (key, version)
);

-- AI 작업 목록. 코드에서 쓰는 key가 여기에 등록되어 있어야 한다.
create table platform.ai_task (
  key          text primary key,           -- 예: call.extract, brief.full, followup.recommend
  description  text not null,
  kind         text not null check (kind in ('generate', 'extract', 'judge', 'transcribe', 'redact')),
  created_at   timestamptz not null default now()
);

-- 생성형 모델 호출 정의. 한 번 등록한 버전은 고치지 않고 새 버전을 만든다.
create table platform.prompt_version (
  id            uuid primary key default app.uuid_v7(),
  task_key      text not null references platform.ai_task (key),
  version       int  not null,
  provider      text not null,             -- anthropic 등
  model         text not null,             -- 버전이 고정된 모델 ID
  params        jsonb not null default '{}',
  system_prompt text not null,
  output_schema jsonb,
  content_hash  text not null,
  -- draft: 등록만. shadow, active: 경로표에 올릴 수 있다. 어느 고객사에 어떤 버전이 도는지는 경로표가 정한다.
  status        text not null default 'draft' check (status in ('draft', 'shadow', 'active', 'retired')),
  created_at    timestamptz not null default now(),
  unique (task_key, version),
  unique (id, task_key)
);

-- 판단 모델(Jev)에 던지는 질문 정의. 지시문은 영어로 쓴다(근거: docs/design/03-ai-layer.md).
create table platform.question_def (
  id            uuid primary key default app.uuid_v7(),
  key           text not null,             -- 예: call.outcome, call.dnc_requested, concept.objection(틀)
  version       int  not null,
  qtype         text not null check (qtype in ('noul', 'choice', 'score')),
  instructions  text not null,
  criteria      jsonb,
  state_spec    jsonb not null default '{}',   -- 어떤 입력을 state에 넣는지
  param_kind    text check (param_kind in ('concept', 'playbook_item')),
                -- 값이 있으면 틀(template) 질문이다. 고객사의 개념 또는 플레이북 항목마다 한 번씩 던지고,
                -- 지시문의 {label}, {description} 자리에 그 항목의 값을 넣는다. 어느 항목인지는 판단의 param_key에 남는다.
  risk_class    text not null default 'medium' check (risk_class in ('low', 'medium', 'high')),
  default_accept real not null default 0.90 check (default_accept between 0.5 and 1),
  status        text not null default 'draft' check (status in ('draft', 'shadow', 'active', 'retired')),
  created_at    timestamptz not null default now(),
  unique (key, version)
);
create unique index question_def_one_active on platform.question_def (key) where status = 'active';

-- 판단 묶음: 한 번의 Jev 요청에 함께 보내는 질문 버전의 목록과 판단 모델. 통화 판단(call.judge)은 묶음 하나를 통째로 보낸다.
-- 판단 결과(ai.judge_pass)는 묶음을 가리키므로 어떤 질문 버전과 어떤 모델로 답했는지가 외래키로 남는다.
-- 질문 하나나 모델을 바꾸면 묶음의 새 버전을 만든다. 그림자 실행과 되돌리기가 묶음 단위로 된다.
-- 같은 전사본에 같은 묶음이면 같은 요청이므로 다시 부르지 않는다(ai.judge_pass의 유일 색인).
create table platform.question_set (
  id          uuid primary key default app.uuid_v7(),
  key         text not null,                 -- 예: call.judge
  version     int  not null,
  model       text not null,                 -- 버전이 고정된 판단 모델 ID
  status      text not null default 'draft' check (status in ('draft', 'shadow', 'active', 'retired')),
  created_at  timestamptz not null default now(),
  unique (key, version)
);
create unique index question_set_one_active on platform.question_set (key) where status = 'active';

create table platform.question_set_member (
  set_id            uuid not null references platform.question_set (id),
  question_key      text not null,
  question_version  int  not null,
  primary key (set_id, question_key),
  foreign key (question_key, question_version) references platform.question_def (key, version)
);

-- 공휴일. 재통화 기본 권장에서 뺀다(고객이 직접 말한 날이면 표시만 붙인다). 운영이 해마다 넣는다.
create table platform.holiday (
  country  text not null default 'KR',
  day      date not null,
  name     text not null,
  primary key (country, day)
);

-- 외부에서 들어온 원본 이벤트(광고 매체 웹훅 등). 고객사를 알아내기 전에 먼저 적재한다.
-- 식별자만 담는다. 문의 내용은 고객사를 확인한 뒤 그 고객사 컨텍스트에서 가져와 core.lead에 넣는다.
-- 수신과 고객사 확인은 app_platform 역할이 맡고, app_rw는 이 테이블을 볼 수 없다.
create table platform.inbound_event (
  id            uuid primary key default app.uuid_v7(),
  source        text not null,             -- meta_leadgen 등
  external_id   text not null,
  tenant_id     uuid references platform.tenant (id),
  payload       jsonb not null,
  status        text not null default 'received'
                check (status in ('received', 'resolved', 'processed', 'ignored', 'failed')),
  error         text,
  received_at   timestamptz not null default now(),
  processed_at  timestamptz,
  unique (source, external_id)
);
create index inbound_event_pending on platform.inbound_event (received_at) where status in ('received', 'resolved');

-- 수신 경로 표: 광고 매체의 식별자(페이지, 양식)가 어느 고객사의 어느 유입 경로인지.
-- 웹훅을 받은 쪽은 이 표만 보고 고객사를 정한다. 고객사 업무 테이블을 읽지 않는다.
create table platform.source_route (
  source          text not null,             -- meta_leadgen 등
  external_key    text not null,             -- 예: <page_id>:<form_id>
  tenant_id       uuid not null references platform.tenant (id),
  lead_source_id  uuid not null,             -- 같은 고객사의 core.lead_source. 복합 외래키는 030에서 건다.
  created_at      timestamptz not null default now(),
  primary key (source, external_key)
);

-- 유입 경로 등록. 현재 컨텍스트의 고객사로만 등록할 수 있고, 이미 다른 고객사가 쓰는 식별자는 가져올 수 없다.
create or replace function platform.register_source_route(p_source text, p_external_key text, p_lead_source_id uuid)
returns void
language plpgsql security definer set search_path = pg_catalog as $$
declare
  v_tenant uuid := app.tenant_id();
begin
  if v_tenant is null or not app.can_configure() then
    raise exception 'not allowed' using errcode = 'insufficient_privilege';
  end if;
  insert into platform.source_route (source, external_key, tenant_id, lead_source_id)
  values (p_source, p_external_key, v_tenant, p_lead_source_id)
  on conflict (source, external_key) do update
    set lead_source_id = excluded.lead_source_id
    where platform.source_route.tenant_id = v_tenant;
  if not found then
    raise exception 'route belongs to another tenant' using errcode = 'insufficient_privilege';
  end if;
end $$;

-- 업종 집계 초기값(ADR 0006). 고객사 id가 없다. 같은 업종 5곳 이상이 기여한 숫자만 있고(n_tenants), 집계 전용 함수
-- platform.refresh_industry_priors(160)만 쓴다. 읽는 곳은 사전 평균 자리(kb.tenant_prior, 연결률 축소)뿐이다.
--   metric   connect(연결률), won(성사율), concept_seen(업종 팩 표준 개념의 출현율), concept_won(그 개념이 나온 문의의 성사율)
--   dim      ''(전체) | cell:<요일×시간대 칸 0~83> | source_kind:<유입 경로 유형> | concept:<업종 팩 개념 키>
create table platform.industry_prior (
  industry_pack_key  text not null,
  metric             text not null check (metric in ('connect', 'won', 'concept_seen', 'concept_won')),
  dim                text not null default '' check (dim ~ '^(|cell:[0-9]{1,2}|source_kind:[a-z_]{1,30}|concept:[a-z][a-z0-9_]{0,60})$'),
  as_of              date not null check (extract(day from as_of) = 1),
  rate               double precision not null check (rate between 0 and 1),
  n_tenants          int not null check (n_tenants >= 5),
  computed_at        timestamptz not null default now(),
  primary key (industry_pack_key, metric, dim, as_of)
);

-- 고객사별 일일 사용량. 과금과 비용 한도에 쓴다. 내용이 아닌 수량만 담는다.
create table platform.usage_daily (
  tenant_id   uuid not null references platform.tenant (id),
  day         date not null,
  metric      text not null,               -- stt_seconds, tokens_in:<model>, tokens_out:<model>, jev_tokens 등
  quantity    numeric not null default 0,
  cost_usd    numeric(12, 6) not null default 0,
  primary key (tenant_id, day, metric)
);

-- 사용량 기록 함수. 현재 컨텍스트의 고객사에만 더할 수 있다.
create or replace function platform.record_usage(p_metric text, p_quantity numeric, p_cost_usd numeric)
returns void
language plpgsql security definer set search_path = pg_catalog as $$
declare
  v_tenant uuid := app.tenant_id();
begin
  if v_tenant is null then
    raise exception 'tenant context is not set';
  end if;
  insert into platform.usage_daily (tenant_id, day, metric, quantity, cost_usd)
  values (v_tenant, (now() at time zone 'UTC')::date, p_metric, p_quantity, p_cost_usd)
  on conflict (tenant_id, day, metric)
  do update set quantity = platform.usage_daily.quantity + excluded.quantity,
                cost_usd = platform.usage_daily.cost_usd + excluded.cost_usd;
end $$;

reset role;

-- API는 platform 테이블을 직접 쓰지 않고 필요한 것만 읽는다.
grant select on platform.tenant, platform.industry_pack, platform.industry_prior, platform.ai_task,
                platform.prompt_version, platform.question_def,
                platform.question_set, platform.question_set_member, platform.holiday to app_rw;
revoke execute on function platform.record_usage(text, numeric, numeric) from public;
grant execute on function platform.record_usage(text, numeric, numeric) to app_rw;
revoke execute on function platform.register_source_route(text, text, uuid) from public;
grant execute on function platform.register_source_route(text, text, uuid) to app_rw;

grant select, insert, update, delete on all tables in schema platform to app_platform;
