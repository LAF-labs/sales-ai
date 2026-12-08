-- 030_core_org.sql
-- 고객사 조직과 설정: 구성원, 팀, 상품, 사용자 정의 항목, 기기, 문의 유입 경로, 광고, 배정 규칙, 재통화 정책.
-- 규칙: 고객사 테이블은 모두 tenant_id를 갖고, unique (tenant_id, id)를 두며,
--       다른 고객사 테이블을 가리키는 외래키는 반드시 (tenant_id, 대상 id) 복합키로 건다.

set role app_owner;

create table core.team (
  tenant_id   uuid not null references platform.tenant (id),
  id          uuid not null default app.uuid_v7(),
  name        text not null,
  created_at  timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, name)
);

create table core.membership (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  user_id       uuid not null references platform.user_account (id),
  role          text not null check (role in ('rep', 'leader', 'admin')),
  team_id       uuid,
  display_name  text not null,
  status        text not null default 'active' check (status in ('invited', 'active', 'disabled')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, user_id),
  foreign key (tenant_id, team_id) references core.team (tenant_id, id)
);
create trigger membership_touch before update on core.membership
  for each row execute function app.touch_updated_at();

-- platform.user_tenant를 core.membership과 맞춘다.
create or replace function core.sync_user_tenant() returns trigger
language plpgsql security definer set search_path = pg_catalog as $$
begin
  if tg_op = 'DELETE' then
    delete from platform.user_tenant where user_id = old.user_id and tenant_id = old.tenant_id;
    return old;
  end if;
  insert into platform.user_tenant (user_id, tenant_id, membership_id, role, active)
  values (new.user_id, new.tenant_id, new.id, new.role, new.status = 'active')
  on conflict (user_id, tenant_id)
  do update set membership_id = excluded.membership_id, role = excluded.role, active = excluded.active;
  return new;
end $$;
create trigger membership_sync after insert or update or delete on core.membership
  for each row execute function core.sync_user_tenant();
revoke execute on function core.sync_user_tenant() from public;

create table core.product (
  tenant_id    uuid not null references platform.tenant (id),
  id           uuid not null default app.uuid_v7(),
  name         text not null,
  description  text,
  attributes   jsonb not null default '{}',
  active       boolean not null default true,
  created_at   timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, name)
);

-- 고객사가 직접 정의하는 항목. 업종마다 다른 정보를 스키마 변경 없이 담는다.
-- extract_from_calls로 표시한 항목이 고객 카드의 닫힌 사실 목록이다(docs/design/07-build-decisions.md 4장).
--   통화 분석은 이 목록의 키로만 사실을 낸다. 목록에 없는 키는 저장하지 않고 개수만 센다(ai.call_analysis.facts_dropped).
--   entity = 'contact'인 항목은 사람에 붙어 재문의에도 그대로 현재 값이고, 'lead'인 항목은 이번 문의에만 속한다.
create table core.custom_field_def (
  tenant_id           uuid not null references platform.tenant (id),
  id                  uuid not null default app.uuid_v7(),
  entity              text not null check (entity in ('lead', 'contact', 'account', 'product')),
  key                 text not null check (key ~ '^[a-z][a-z0-9_]{0,40}$'),
  label               text not null,
  dtype               text not null check (dtype in ('text', 'number', 'boolean', 'date', 'select', 'multiselect')),
  options             jsonb,                             -- select, multiselect의 선택지 ["a", "b"]
  is_pii              boolean not null default false,    -- true면 AI 호출 전에 가린다
  use_in_ai           boolean not null default true,     -- 브리프와 판단의 입력으로 쓸지
  extract_from_calls  boolean not null default false,    -- 통화에서 이 항목을 뽑아 고객 카드에 올린다
  description         text not null default '',          -- 추출 지시의 항목 설명. 고객사 고정 구획(캐시)에 들어간다
  stale_after         interval,                          -- 값이 이 기간보다 오래되면 카드에 "오래됨"을 붙인다
  ask_rank            smallint,                          -- 값이 비었을 때 "확인할 것"에 올리는 순서(작을수록 먼저). null이면 올리지 않는다
  status              text not null default 'active' check (status in ('active', 'retired')),
  created_at          timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, entity, key),
  -- 개인정보 항목은 모델이 뽑게 하지 않는다(가린 글에서 뽑을 수도 없다).
  constraint custom_field_fact_not_pii check (not (is_pii and extract_from_calls)),
  check (not extract_from_calls or (entity in ('lead', 'contact') and use_in_ai)),
  check (dtype not in ('select', 'multiselect') or jsonb_typeof(options) = 'array'),
  check (stale_after is null or stale_after > interval '0')
);
-- 같은 키를 문의와 연락처 양쪽에 두면 카드에서 어느 쪽 값인지 갈린다. 추출 항목의 키는 고객사 안에서 하나다.
create unique index custom_field_fact_key on core.custom_field_def (tenant_id, key)
  where extract_from_calls and status = 'active';

-- 사실 항목은 고객사당 30개까지. 추출 지시와 카드(약 1,000토큰)의 크기를 묶어 둔다.
-- 동시에 두 항목을 켜도 넘지 않도록 고객사 단위 잠금 뒤에 센다(READ COMMITTED에서 앞 거래의 행이 보인다).
create or replace function core.custom_field_fact_cap() returns trigger
language plpgsql as $$
declare
  v_n int;
begin
  if new.extract_from_calls and new.status = 'active' then
    perform pg_advisory_xact_lock(hashtext('core.custom_field_def'), hashtext(new.tenant_id::text));
    select count(*) into v_n from core.custom_field_def
    where tenant_id = new.tenant_id and extract_from_calls and status = 'active';
    if v_n > 30 then
      raise exception '고객 카드 사실 항목은 고객사당 30개까지다(지금 %개)', v_n using errcode = 'check_violation';
    end if;
  end if;
  return null;
end $$;
create constraint trigger custom_field_fact_cap
  after insert or update of extract_from_calls, status on core.custom_field_def
  for each row execute function core.custom_field_fact_cap();

-- 항목 값 하나를 항목의 형식에 맞춰 정리한다. 맞지 않으면 null(버린다).
-- 양식 값(core.lead.attributes)과 통화 추출 값(ai.call_analysis.facts)이 같은 규칙을 거친다.
create or replace function core.normalize_field_value(p_dtype text, p_options jsonb, p_value jsonb) returns jsonb
language plpgsql immutable parallel safe as $$
declare
  v_text text;
  v_arr  jsonb;
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    return null;
  end if;
  case p_dtype
    when 'text' then
      if jsonb_typeof(p_value) not in ('string', 'number', 'boolean') then return null; end if;
      v_text := btrim(p_value #>> '{}');
      if v_text = '' or char_length(v_text) > 200 then return null; end if;
      return to_jsonb(v_text);
    when 'number' then
      if jsonb_typeof(p_value) = 'number' then return p_value; end if;
      if jsonb_typeof(p_value) = 'string' then
        v_text := replace(btrim(p_value #>> '{}'), ',', '');
        if v_text ~ '^-?[0-9]{1,15}(\.[0-9]{1,6})?$' then return to_jsonb(v_text::numeric); end if;
      end if;
      return null;
    when 'boolean' then
      if jsonb_typeof(p_value) = 'boolean' then return p_value; end if;
      return null;
    when 'date' then
      if jsonb_typeof(p_value) = 'string' and (p_value #>> '{}') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
        begin
          return to_jsonb(((p_value #>> '{}')::date)::text);
        exception when datetime_field_overflow or invalid_datetime_format then
          return null;
        end;
      end if;
      return null;
    when 'select' then
      if jsonb_typeof(p_value) = 'string' and coalesce(p_options, '[]') @> jsonb_build_array(p_value) then
        return p_value;
      end if;
      return null;
    when 'multiselect' then
      if jsonb_typeof(p_value) = 'string' then p_value := jsonb_build_array(p_value); end if;
      if jsonb_typeof(p_value) <> 'array' then return null; end if;
      select jsonb_agg(distinct e order by e) into v_arr
      from jsonb_array_elements(p_value) e
      where jsonb_typeof(e) = 'string' and coalesce(p_options, '[]') @> jsonb_build_array(e);
      return v_arr;
    else
      return null;
  end case;
end $$;

create table core.device (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  membership_id     uuid not null,
  platform          text not null default 'android',
  model             text,
  os_version        text,
  app_version       text,
  push_token_enc    bytea,
  recording_access  text not null default 'unknown'
                    check (recording_access in ('unknown', 'granted', 'denied', 'auto_record_off', 'unsupported')),
  last_seen_at      timestamptz,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, membership_id) references core.membership (tenant_id, id)
);

create table core.lead_source (
  tenant_id        uuid not null references platform.tenant (id),
  id               uuid not null default app.uuid_v7(),
  kind             text not null check (kind in ('meta_lead_ads', 'webhook', 'web_form', 'import', 'manual')),
  name             text not null,
  external_ref     jsonb not null default '{}',   -- page_id, form_id 등
  credentials_ref  text,                          -- 비밀 저장소의 참조. 토큰 자체는 DB에 두지 않는다.
  active           boolean not null default true,
  created_at       timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id)
);

-- 수신 경로(platform.source_route)가 가리키는 유입 경로는 같은 고객사의 것이어야 한다.
-- 표가 020에서 먼저 만들어지므로 외래키는 여기서 건다.
alter table platform.source_route
  add constraint source_route_lead_source_fk
  foreign key (tenant_id, lead_source_id) references core.lead_source (tenant_id, id);

create table core.campaign (
  tenant_id             uuid not null references platform.tenant (id),
  id                    uuid not null default app.uuid_v7(),
  source_id             uuid not null,
  external_campaign_id  text,
  external_adset_id     text,
  external_ad_id        text,
  name                  text,
  creative_summary      text,     -- 광고 문구 요약. 브리프의 입력으로 쓴다.
  meta                  jsonb not null default '{}',
  created_at            timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, source_id) references core.lead_source (tenant_id, id)
);
create unique index campaign_external_uq
  on core.campaign (tenant_id, source_id, coalesce(external_ad_id, ''), coalesce(external_adset_id, ''), coalesce(external_campaign_id, ''));

create table core.assignment_rule (
  tenant_id   uuid not null references platform.tenant (id),
  id          uuid not null default app.uuid_v7(),
  name        text not null,
  priority    int  not null default 100,
  conditions  jsonb not null default '{}',    -- 유입 경로, 상품, 사용자 정의 항목 조건
  strategy    text not null check (strategy in ('round_robin', 'weighted', 'least_loaded', 'manual')),
  targets     jsonb not null default '[]',    -- 대상 구성원 또는 팀, 가중치, 일일 상한
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id)
);

-- 재통화 정책. 리더가 대략의 범위를 정하고 AI는 그 안에서만 권장한다.
create table core.follow_up_policy (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  product_id        uuid,                           -- null이면 고객사 기본 정책
  version           int  not null default 1,
  max_rounds        int  not null default 3 check (max_rounds between 1 and 20),
  min_gap           interval not null default interval '2 hours',
  max_gap           interval not null default interval '30 days',
  default_gaps      jsonb not null default '["1 day", "3 days", "7 days"]',
  call_hours        jsonb not null default '{"start": "09:00", "end": "20:00", "days": [1, 2, 3, 4, 5]}',
  auto_close_after  interval not null default interval '45 days',
  -- 통화 목록(core.rep_worklist)의 규칙
  min_attempts      int  not null default 3 check (min_attempts between 1 and 10),   -- 이만큼 걸기 전의 문의는 늘 위에
  retry_gaps        jsonb not null default '["2 hours", "4 hours", "1 day"]'
                      check (jsonb_typeof(retry_gaps) = 'array' and jsonb_array_length(retry_gaps) between 1 and 10),
                                                    -- 연속 미연결 n번째 뒤의 재시도 간격(마지막 값이 이후에도 쓰인다)
  avoid_failed_cell boolean not null default true,  -- 이 문의가 지금 칸(요일×시간대)에서 미연결로 끝난 적이 있으면 뒤로
  active            boolean not null default true,
  created_by        uuid,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, product_id) references core.product (tenant_id, id),
  foreign key (tenant_id, created_by) references core.membership (tenant_id, id),
  check (min_gap < max_gap)
);
create unique index follow_up_policy_one_active
  on core.follow_up_policy (tenant_id, coalesce(product_id, '00000000-0000-0000-0000-000000000000'::uuid))
  where active;

-- 권한: 구성원 전원이 읽고, 설정 권한이 있는 역할만 바꾼다.
call app.rls_tenant_write_guard('core.team',             'app.can_configure()');
call app.rls_tenant_write_guard('core.membership',       'app.can_configure()');
call app.rls_tenant_write_guard('core.product',          'app.can_configure()');
call app.rls_tenant_write_guard('core.custom_field_def', 'app.can_configure()');
call app.rls_tenant_write_guard('core.lead_source',      'app.can_configure()');
call app.rls_tenant_write_guard('core.campaign',         'app.can_configure()');
call app.rls_tenant_write_guard('core.assignment_rule',  'app.can_configure()');
call app.rls_tenant_write_guard('core.follow_up_policy', 'app.can_configure() or app.can_curate()');

-- 기기는 본인 것만 등록, 수정한다. 설정 권한자는 전체를 본다.
call app.rls_tenant_restricted('core.device',
  '(select app.can_configure()) or (select app.can_curate()) or membership_id = (select app.membership_id())');

reset role;
