-- 050_core_sales.sql
-- 영업 업무 데이터: 거래처, 연락처, 문의(리드), 배정 이력, 통화, 녹음 업로드, 전사, 재통화, 성과 집계, 감사 기록.
-- 전사 본문은 구간마다 행을 두지 않고 전사본 한 건에 암호화한 문서 하나로 둔다(행 수와 색인 부담을 줄인다).
-- 열람 규칙: 리더 이상은 고객사 전체를, 영업사원은 본인에게 배정된 문의와 그에 딸린 기록만 본다.
--            이 규칙은 core.lead의 정책 하나에 있고, 딸린 테이블은 "보이는 문의에 속하는가"로 따라간다
--            (app.rls_by_lead, app.rls_by_contact).
-- 고객 카드는 문의가 아니라 연락처에 붙으므로 ai.customer_card에 있다(060_ai.sql, 계산은 110_customer_card.sql).

set role app_owner;

-- 거래처(기업 고객일 때만 쓴다).
create table core.account (
  tenant_id   uuid not null references platform.tenant (id),
  id          uuid not null default app.uuid_v7(),
  name        text not null,
  attributes  jsonb not null default '{}',
  created_at  timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id)
);

-- 연락처(사람). 이름과 전화번호는 고객사 전용 키로 암호화해 저장한다.
-- phone_bidx는 정규화한 전화번호의 HMAC으로, 통화와 문의를 번호로 맞출 때만 쓴다.
create table core.contact (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  account_id    uuid,
  kind          text not null default 'individual' check (kind in ('individual', 'company_contact')),
  name_enc      bytea,
  phone_enc     bytea,
  phone_bidx    bytea,
  email_enc     bytea,
  attributes    jsonb not null default '{}',
  do_not_call   boolean not null default false,
  dnc_reason    text,
  dnc_at        timestamptz,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, account_id) references core.account (tenant_id, id),
  check (not do_not_call or dnc_at is not null)
);
create index contact_phone on core.contact (tenant_id, phone_bidx) where phone_bidx is not null;
create trigger contact_touch before update on core.contact
  for each row execute function app.touch_updated_at();

-- 문의(리드). 같은 사람이 다시 문의하면 연락처는 같고 문의는 새로 생긴다.
create table core.lead (
  tenant_id               uuid not null references platform.tenant (id),
  id                      uuid not null default app.uuid_v7(),
  contact_id              uuid not null,
  source_id               uuid,
  campaign_id             uuid,
  product_id              uuid,
  external_id             text,                   -- 광고 매체의 문의 id
  received_at             timestamptz not null default now(),
  form_answers            jsonb not null default '{}',
  attributes              jsonb not null default '{}',    -- core.custom_field_def에 정의된 항목
  consent                 jsonb not null default '{}',    -- 수집 시 동의 문구 버전과 시각
  status                  text not null default 'new' check (status in (
                            'new',          -- 접수됨, 미배정
                            'assigned',     -- 배정됨, 첫 통화 전
                            'in_progress',  -- 통화 진행 중
                            'won', 'lost',
                            'invalid',      -- 잘못된 번호, 중복, 장난
                            'do_not_contact')),
  assigned_membership_id  uuid,
  assigned_at             timestamptz,
  first_call_at           timestamptz,
  round_count             int not null default 0,         -- 대화가 성립한 통화 수(차수)
  max_rounds_override     int,                            -- 리더가 이 문의만 연장한 경우
  priority_score          real,                           -- 0~1, 접수 시 우선순위 판단
  next_action_at          timestamptz,                    -- 다음에 할 일의 시각(목록 정렬용)
  outcome_reason_id       uuid,                           -- kb.concept(outcome_reason)
  closing_call_id         uuid,
  closed_at               timestamptz,
  won_amount              numeric(14, 2),
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, contact_id)             references core.contact (tenant_id, id),
  foreign key (tenant_id, source_id)              references core.lead_source (tenant_id, id),
  foreign key (tenant_id, campaign_id)            references core.campaign (tenant_id, id),
  foreign key (tenant_id, product_id)             references core.product (tenant_id, id),
  foreign key (tenant_id, assigned_membership_id) references core.membership (tenant_id, id),
  foreign key (tenant_id, outcome_reason_id)      references kb.concept (tenant_id, id),
  check (status not in ('won', 'lost') or closed_at is not null),
  check (status = 'new' or status in ('invalid', 'do_not_contact') or assigned_membership_id is not null)
);
create unique index lead_external_uq on core.lead (tenant_id, source_id, external_id) where external_id is not null;
create index lead_rep_worklist on core.lead (tenant_id, assigned_membership_id, status, next_action_at);
create index lead_inbox        on core.lead (tenant_id, status, received_at desc);
create index lead_by_campaign  on core.lead (tenant_id, campaign_id, received_at desc);
create index lead_by_contact   on core.lead (tenant_id, contact_id);
create trigger lead_touch before update on core.lead
  for each row execute function app.touch_updated_at();

-- 배정 이력.
create table core.lead_assignment (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  lead_id        uuid not null,
  membership_id  uuid not null,
  rule_id        uuid,
  reason         text not null default 'rule' check (reason in ('rule', 'manual', 'reassign', 'import')),
  assigned_by    uuid,
  started_at     timestamptz not null default now(),
  ended_at       timestamptz,
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id),
  foreign key (tenant_id, rule_id)       references core.assignment_rule (tenant_id, id),
  foreign key (tenant_id, assigned_by)   references core.membership (tenant_id, id)
);
create index lead_assignment_by_lead on core.lead_assignment (tenant_id, lead_id, started_at desc);
create unique index lead_assignment_one_open on core.lead_assignment (tenant_id, lead_id) where ended_at is null;

-- 통화. 연결되지 않은 시도도 한 줄이다. round_no는 대화가 성립한 통화에만 붙는다.
create table core.call (
  tenant_id           uuid not null references platform.tenant (id),
  id                  uuid not null default app.uuid_v7(),
  lead_id             uuid not null,
  membership_id       uuid not null,          -- 통화한 영업사원
  device_id           uuid,
  client_call_ref     text,                   -- 기기가 만든 식별자(중복 업로드 방지)
  direction           text not null default 'outbound' check (direction in ('outbound', 'inbound')),
  started_at          timestamptz not null,
  ended_at            timestamptz,
  talk_seconds        int,
  connected           boolean,
  conversation_class  text check (conversation_class in (
                        'no_answer', 'voicemail', 'wrong_person', 'brief', 'conversation')),
  round_no            int,
  capture_status      text not null default 'none' check (capture_status in (
                        'none', 'no_recording', 'pending_upload', 'uploaded',
                        'transcribing', 'transcribed', 'analyzed', 'failed')),
  outcome             text check (outcome in (
                        'purchased', 'positive', 'undecided', 'declined', 'callback_requested', 'do_not_contact')),
  outcome_source      text check (outcome_source in ('jev', 'llm', 'human', 'rule')),
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)       references core.lead (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id),
  foreign key (tenant_id, device_id)     references core.device (tenant_id, id),
  check (ended_at is null or ended_at >= started_at)
);
create unique index call_client_ref_uq on core.call (tenant_id, device_id, client_call_ref) where client_call_ref is not null;
create unique index call_round_uq      on core.call (tenant_id, lead_id, round_no) where round_no is not null;
create index call_by_lead on core.call (tenant_id, lead_id, started_at);
create index call_by_rep  on core.call (tenant_id, membership_id, started_at desc);
create trigger call_touch before update on core.call
  for each row execute function app.touch_updated_at();

alter table core.lead
  add foreign key (tenant_id, closing_call_id) references core.call (tenant_id, id);

-- 녹음 파일의 일시 보관 기록. 파일은 전사가 끝나면 지우고, 이 줄은 지웠다는 증빙으로 남긴다.
create table core.recording_upload (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  call_id            uuid not null,
  lead_id            uuid not null,
  object_key         text not null,          -- 임시 저장소의 경로. 고객사별 접두사 아래에만 둔다.
  bytes              bigint,
  duration_ms        int,
  sha256             bytea,
  codec              text,
  status             text not null default 'requested' check (status in (
                       'requested', 'uploaded', 'transcribed', 'deleted', 'failed', 'expired')),
  uploaded_at        timestamptz,
  delete_after       timestamptz not null,   -- 처리 실패 시에도 이 시각이 지나면 지운다
  deleted_at         timestamptz,
  delete_verified_at timestamptz,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id) references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id) references core.lead (tenant_id, id),
  check (status <> 'deleted' or deleted_at is not null)
);
create index recording_upload_undeleted on core.recording_upload (delete_after) where deleted_at is null;

-- 전사본. 민감 정보를 가린 뒤의 글만 저장한다. 가리기 전의 글은 어디에도 저장하지 않는다.
create table core.transcript (
  tenant_id          uuid not null references platform.tenant (id),
  id                 uuid not null default app.uuid_v7(),
  call_id            uuid not null,
  lead_id            uuid not null,
  version            int  not null default 1,
  is_current         boolean not null default true,
  stt_provider       text not null,
  stt_model          text not null,
  language           text not null default 'ko',
  duration_ms        int,
  segment_count      int not null default 0,
  token_estimate     int,
  body_enc           bytea,                         -- 구간 배열 [{seq, speaker, start_ms, end_ms, text, confidence}]을
                                                    -- 압축한 뒤 고객사 전용 키로 암호화한 것. 근거는 seq로 가리킨다.
  body_purged_at     timestamptz,                   -- 보존 기간이 지나 본문을 지운 시각. 행과 수치는 남는다.
  quality            jsonb not null default '{}',   -- 평균 신뢰도, 화자 구분 품질 등
  metrics            jsonb not null default '{}',   -- 발화 비율, 가장 긴 연속 발화, 질문 수 등 본문 없이 쓸 수 있는 수치
  redaction_version  text not null,
  redaction_summary  jsonb not null default '{}',   -- 가린 항목의 종류별 개수
  run_id             uuid,
  created_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, call_id, version),
  foreign key (tenant_id, call_id) references core.call (tenant_id, id),
  foreign key (tenant_id, lead_id) references core.lead (tenant_id, id),
  -- 본문이 있거나, 지운 시각이 있거나 둘 중 하나다.
  check ((body_enc is not null) <> (body_purged_at is not null))
);
create unique index transcript_one_current on core.transcript (tenant_id, call_id) where is_current;
create index transcript_purge_due on core.transcript (tenant_id, created_at) where body_enc is not null;

-- 정규화 슬롯: 모델이 고객의 말에서 뽑는 "언제"의 닫힌 형식. 날짜 계산은 코드가 한다(core.resolve_slot, 120_scheduling.sql).
--   {"day":  {"kind": "weekday",  "weekday": 1~7(월~일), "week": "this" | "next" | "unspecified"}
--          | {"kind": "relative", "amount": 0~365, "unit": "minute" | "hour" | "day" | "week" | "month"}
--          | {"kind": "date",     "month": 1~12 또는 null, "day": 1~31}
--          | {"kind": "period",   "period": "weekend" | "this_week" | "next_week" | "month_start" | "month_mid" | "month_end" | "next_month"}
--          | {"kind": "none"},
--    "part": "morning" | "lunch" | "afternoon" | "evening" | "night" | "any",
--    "time": {"hour": 0~23, "minute": 0~59} 또는 null,
--    "approx": true | false}
-- JSON 정수 하나를 int로. 정수가 아니면 null. 형 변환 오류 없이 검사하려고 쓴다.
create or replace function core.jsonb_int(j jsonb) returns int
language sql immutable parallel safe as $$
  select case when jsonb_typeof(j) = 'number' and (j #>> '{}') ~ '^-?[0-9]{1,9}$' then (j #>> '{}')::int end
$$;

create or replace function core.slot_is_valid(p jsonb) returns boolean
language sql immutable parallel safe as $$
  select coalesce(
    jsonb_typeof(p) = 'object'
    and not exists (select 1 from jsonb_object_keys(p) k where k not in ('day', 'part', 'time', 'approx'))
    and jsonb_typeof(p -> 'day') = 'object'
    and case p #>> '{day,kind}'
          when 'weekday'  then core.jsonb_int(p #> '{day,weekday}') between 1 and 7
                               and (p #>> '{day,week}') in ('this', 'next', 'unspecified')
          when 'relative' then core.jsonb_int(p #> '{day,amount}') between 0 and 365
                               and (p #>> '{day,unit}') in ('minute', 'hour', 'day', 'week', 'month')
          when 'date'     then core.jsonb_int(p #> '{day,day}') between 1 and 31
                               and (coalesce(jsonb_typeof(p #> '{day,month}'), 'null') = 'null'
                                    or core.jsonb_int(p #> '{day,month}') between 1 and 12)
          when 'period'   then (p #>> '{day,period}') in ('weekend', 'this_week', 'next_week',
                                                          'month_start', 'month_mid', 'month_end', 'next_month')
          when 'none'     then true
          else false
        end
    and (p ->> 'part') in ('morning', 'lunch', 'afternoon', 'evening', 'night', 'any')
    and (coalesce(jsonb_typeof(p -> 'time'), 'null') = 'null'
         or (core.jsonb_int(p #> '{time,hour}') between 0 and 23
             and core.jsonb_int(p #> '{time,minute}') between 0 and 59))
    and jsonb_typeof(p -> 'approx') = 'boolean',
  false)
$$;

-- 재통화. AI는 권장 구간과 안내할 내용을 채우고, 일정은 영업사원이 확정한다.
create table core.follow_up (
  tenant_id            uuid not null references platform.tenant (id),
  id                   uuid not null default app.uuid_v7(),
  lead_id              uuid not null,
  after_call_id        uuid,
  round_no             int not null,              -- 이 재통화가 몇 차 통화가 되는지
  policy_id            uuid,
  recommended_from     timestamptz,
  recommended_to       timestamptz,
  recommendation       jsonb not null default '{}',   -- 근거(고객 발언 위치), 안내할 내용, 주의할 점
  recommended_action   text not null default 'call' check (recommended_action in ('call', 'close', 'stop_contact')),
  run_id               uuid,
  status               text not null default 'recommended' check (status in (
                         'recommended', 'scheduled', 'done', 'skipped', 'cancelled', 'expired')),
  scheduled_at         timestamptz,               -- 영업사원이 확정한 시각
  scheduled_by         uuid,
  within_recommended   boolean,                   -- 확정 시각이 권장 구간 안인지
  completed_call_id    uuid,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, lead_id)           references core.lead (tenant_id, id),
  foreign key (tenant_id, after_call_id)     references core.call (tenant_id, id),
  foreign key (tenant_id, completed_call_id) references core.call (tenant_id, id),
  foreign key (tenant_id, policy_id)         references core.follow_up_policy (tenant_id, id),
  foreign key (tenant_id, scheduled_by)      references core.membership (tenant_id, id),
  check (recommended_to is null or recommended_from is null or recommended_to >= recommended_from),
  -- 일정은 사람이 확정한다.
  check (status <> 'scheduled' or (scheduled_at is not null and scheduled_by is not null))
);
create index follow_up_due on core.follow_up (tenant_id, scheduled_at) where status = 'scheduled';
create index follow_up_by_lead on core.follow_up (tenant_id, lead_id, round_no);
create trigger follow_up_touch before update on core.follow_up
  for each row execute function app.touch_updated_at();

-- 영업사원별 일일 성과 집계. 워커가 갱신한다.
create table core.rep_daily_stats (
  tenant_id            uuid not null references platform.tenant (id),
  day                  date not null,
  membership_id        uuid not null,
  leads_assigned       int not null default 0,
  first_calls          int not null default 0,
  call_attempts        int not null default 0,
  conversations        int not null default 0,
  talk_seconds         int not null default 0,
  won                  int not null default 0,
  won_on_first_round   int not null default 0,
  lost                 int not null default 0,
  follow_ups_due       int not null default 0,
  follow_ups_on_time   int not null default 0,
  first_call_delay_sec bigint not null default 0,   -- 합계. 평균은 first_calls로 나눈다.
  primary key (tenant_id, day, membership_id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id)
);

-- 감사 기록. 추가만 가능하다. 월별로 분할한다.
create table core.audit_log (
  tenant_id       uuid not null references platform.tenant (id),
  id              uuid not null default app.uuid_v7(),
  created_at      timestamptz not null default now(),
  actor_kind      text not null check (actor_kind in ('member', 'operator', 'system')),
  actor_id        uuid,
  action          text not null,           -- 예: transcript.read, lead.reassign, proposal.approve
  entity          text,
  entity_id       uuid,
  detail          jsonb not null default '{}',
  primary key (tenant_id, id, created_at)
) partition by range (created_at);
create table core.audit_log_default partition of core.audit_log default;
create index audit_log_by_entity on core.audit_log (tenant_id, entity, entity_id, created_at desc);

-- 다른 시스템으로 내보낼 이벤트(트랜잭션 아웃박스).
create table core.outbox_event (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  topic         text not null,             -- 예: call.uploaded, transcript.ready, lead.assigned
  payload       jsonb not null,            -- 식별자만 담는다. 내용은 담지 않는다.
  created_at    timestamptz not null default now(),
  published_at  timestamptz,
  primary key (id),
  unique (tenant_id, id)
);
create index outbox_unpublished on core.outbox_event (created_at) where published_at is null;

-- ---------------------------------------------------------------------------
-- 권한
-- ---------------------------------------------------------------------------

-- 문의: 리더 이상은 전체, 영업사원은 본인 담당만. 영업사원은 담당자를 바꿀 수 없다.
call app.rls('core.lead',
  '(select app.sees_all_content()) or assigned_membership_id = (select app.membership_id())',
  '(select app.sees_all_content()) or assigned_membership_id = (select app.membership_id())');

-- 보이는 문의에 딸린 기록만 보인다. core.lead의 정책이 하위 질의에도 그대로 적용된다.
call app.rls_by_lead('core.call',             '(select app.sees_all_content()) or {visible}');
call app.rls_by_lead('core.follow_up',        '(select app.sees_all_content()) or {visible}');
call app.rls_by_lead('core.recording_upload', '(select app.sees_all_content()) or {visible}');

-- 전사본은 워커만 쓴다.
call app.rls_by_lead('core.transcript', '(select app.is_system())');

-- 연락처와 거래처: 보이는 문의에 연결된 것만.
call app.rls_by_contact('core.contact', '(select app.sees_all_content()) or {visible}', 'id');

call app.rls('core.account',
  '(select app.sees_all_content()) or exists (select 1 from core.contact c where c.tenant_id = {t}.tenant_id and c.account_id = {t}.id)',
  '(select app.sees_all_content())');

-- 배정 이력: 본인 것만. 배정은 리더 이상 또는 시스템이 한다.
call app.rls('core.lead_assignment',
  '(select app.sees_all_content()) or membership_id = (select app.membership_id())',
  '(select app.sees_all_content())');

-- 성과: 영업사원은 본인 것만. 집계는 워커가 쓴다.
call app.rls('core.rep_daily_stats',
  '(select app.can_curate()) or membership_id = (select app.membership_id())',
  '(select app.is_system())');

-- 감사 기록: 누구나 추가, 리더 이상만 조회, 수정과 삭제는 없음.
alter table core.audit_log enable row level security;
alter table core.audit_log force row level security;
create policy tenant_insert on core.audit_log for insert
  with check (tenant_id = (select app.tenant_id()));
create policy tenant_select on core.audit_log for select
  using (tenant_id = (select app.tenant_id()) and (select app.sees_all_content()));
grant select, insert on core.audit_log to app_rw;

-- 아웃박스: 누구나 추가, 발행은 워커만.
call app.rls('core.outbox_event', '(select app.is_system())', 'true');

reset role;
