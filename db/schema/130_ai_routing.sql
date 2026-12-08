-- 130_ai_routing.sql
-- 모델 경로표와 단가표, 변경 관문의 기록, 결정 난수, 단계 실행 기록, 결정 기록, 고객사 프롬프트 블록.
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 1장, 2장, 6장

set role app_owner;

-- ---------------------------------------------------------------------------
-- 단가표. 원가는 코드가 ai.run의 토큰과 그날의 단가로 계산한다. 단가가 바뀌면 행을 더한다.
create table platform.model_price (
  provider                  text not null,
  model                     text not null,
  effective_from            date not null,
  input_per_mtok            numeric(10, 4),   -- USD / 100만 토큰
  output_per_mtok           numeric(10, 4),
  cache_read_per_mtok       numeric(10, 4),
  cache_write_5m_per_mtok   numeric(10, 4),
  cache_write_1h_per_mtok   numeric(10, 4),
  batch_discount            numeric(4, 3) not null default 0 check (batch_discount between 0 and 1),
  long_input_threshold      int,              -- 이 토큰 수를 넘는 요청은 아래 단가
  long_input_per_mtok       numeric(10, 4),
  long_output_per_mtok      numeric(10, 4),
  audio_per_hour            numeric(10, 4),   -- 전사
  source                    text not null,    -- 확인한 곳(공식 가격표 등)
  primary key (provider, model, effective_from),
  check ((long_input_threshold is null) = (long_input_per_mtok is null))
);

-- ---------------------------------------------------------------------------
-- 변경 관문의 기록. 프롬프트, 질문, 모델 변경은 정답 세트 → 그림자 → 일부 적용 → 전체 순서로만 올라간다.
create table platform.eval_run (
  id                          uuid primary key default app.uuid_v7(),
  prompt_version_id           uuid not null references platform.prompt_version (id),
  baseline_prompt_version_id  uuid references platform.prompt_version (id),
  stage                       text not null check (stage in ('gold', 'shadow', 'canary')),
  -- {n, recall, precision, cost_per_call_usd, p95_latency_ms, baseline: {...}}
  metrics                     jsonb not null check (jsonb_typeof(metrics) = 'object'),
  passed                      boolean not null,
  reasons                     text[] not null default '{}',
  decided_by                  uuid references platform.user_account (id),
  created_at                  timestamptz not null default now()
);
create index eval_run_by_version on platform.eval_run (prompt_version_id, stage) where passed;

create or replace function platform.eval_passed(p_version uuid, p_stage text) returns boolean
language sql stable as $$
  select exists (select 1 from platform.eval_run e
                 where e.prompt_version_id = p_version and e.stage = p_stage and e.passed)
$$;

-- ---------------------------------------------------------------------------
-- 등록한 정의는 고치지 않는다. 바꾸려면 새 버전을 만든다(prompts/ 파일을 고치고 등록기가 새 버전으로 넣는다).
-- 단계 기록의 입력 해시가 버전 id와 내용 해시를 담으므로, 같은 id의 내용이 바뀌면 지난 결과가 새 내용의 결과처럼 읽힌다.
-- 상태(status)만 바꿀 수 있다. 내용 해시는 DB가 계산한다(넣는 쪽이 준 값은 덮어쓴다).
create or replace function platform.prompt_version_guard() returns trigger
language plpgsql as $$
begin
  new.content_hash := encode(sha256(convert_to(
    jsonb_build_array(new.task_key, new.provider, new.model, new.params, new.system_prompt, new.output_schema)::text, 'UTF8')), 'hex');
  if tg_op = 'UPDATE' and (new.id, new.task_key, new.version, new.content_hash)
                          is distinct from (old.id, old.task_key, old.version, old.content_hash) then
    raise exception 'prompt version %/% is immutable; register a new version', old.task_key, old.version
      using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger prompt_version_guard before insert or update on platform.prompt_version
  for each row execute function platform.prompt_version_guard();

create or replace function platform.question_def_guard() returns trigger
language plpgsql as $$
begin
  if (new.id, new.key, new.version, new.qtype, new.instructions, new.criteria, new.state_spec, new.param_kind,
      new.risk_class, new.default_accept)
     is distinct from
     (old.id, old.key, old.version, old.qtype, old.instructions, old.criteria, old.state_spec, old.param_kind,
      old.risk_class, old.default_accept) then
    raise exception 'question %/% is immutable; register a new version', old.key, old.version using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger question_def_guard before update on platform.question_def
  for each row execute function platform.question_def_guard();

-- 판단 묶음: 모델은 바꾸지 않는다(바꾸려면 새 버전). 구성원은 초안일 때만 넣고 빼며, 고치지는 않는다.
create or replace function platform.question_set_guard() returns trigger
language plpgsql as $$
begin
  if (new.id, new.key, new.version, new.model) is distinct from (old.id, old.key, old.version, old.model) then
    raise exception 'question set %/% is immutable; register a new version', old.key, old.version using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger question_set_guard before update on platform.question_set
  for each row execute function platform.question_set_guard();

create or replace function platform.question_set_member_guard() returns trigger
language plpgsql as $$
declare
  v_status text;
begin
  select s.status into v_status from platform.question_set s
  where s.id = case when tg_op = 'DELETE' then old.set_id else new.set_id end;
  if tg_op = 'UPDATE' or v_status is distinct from 'draft' then
    raise exception 'question set members change only while the set is a draft' using errcode = 'check_violation';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
create trigger question_set_member_guard before insert or update or delete on platform.question_set_member
  for each row execute function platform.question_set_member_guard();

create or replace function platform.industry_pack_guard() returns trigger
language plpgsql as $$
begin
  if (new.key, new.version, new.title, new.content) is distinct from (old.key, old.version, old.title, old.content) then
    raise exception 'industry pack %/% is immutable; register a new version', old.key, old.version using errcode = 'check_violation';
  end if;
  return new;
end $$;
create trigger industry_pack_guard before update on platform.industry_pack
  for each row execute function platform.industry_pack_guard();

-- ---------------------------------------------------------------------------
-- 경로표: 과제 × 채널 × 차선. 채널은 고객사의 AI 구성(platform.tenant.ai_channel).
--   active  기본으로 도는 버전
--   canary  share 비율의 대상에서만 도는 버전(일부 적용)
--   shadow  결과를 쓰지 않고 기록만 하는 버전(그림자)
create table platform.prompt_route (
  task_key           text not null references platform.ai_task (key),
  channel            text not null check (channel ~ '^[a-z][a-z0-9_]{0,30}$'),
  lane               text not null check (lane in ('active', 'canary', 'shadow')),
  prompt_version_id  uuid not null,
  share              real not null default 1 check (share > 0 and share <= 1),
  updated_at         timestamptz not null default now(),
  primary key (task_key, channel, lane),
  foreign key (prompt_version_id, task_key) references platform.prompt_version (id, task_key),
  check (lane = 'canary' or share = 1)
);

-- 경로에 올리려면 앞 관문을 통과해야 한다. DB가 강제한다.
--   shadow ← 정답 세트 통과, canary ← 그림자 통과, active ← 일부 적용 통과
--   active의 예외는 하나다: 그 과제에 처음 등록한 버전이고 정답 세트를 통과했다(비교할 기준 버전이 없는 첫 출시).
--   관문 기록은 버전에 붙으므로 한 채널에서 통과한 버전은 다른 채널에도 그대로 올릴 수 있다.
--   "active 경로가 하나도 없으면 통과" 같은 규칙은 두지 않는다. 지우고 다시 넣으면 관문을 건너뛸 수 있다.
create or replace function platform.prompt_route_guard() returns trigger
language plpgsql as $$
declare
  v_status text;
  v_version int;
  v_need text;
begin
  select status, version into v_status, v_version from platform.prompt_version where id = new.prompt_version_id;
  if v_status not in ('shadow', 'active') or (new.lane <> 'shadow' and v_status <> 'active') then
    raise exception 'prompt version % (status %) cannot serve lane %', new.prompt_version_id, v_status, new.lane
      using errcode = 'check_violation';
  end if;
  v_need := case new.lane when 'shadow' then 'gold' when 'canary' then 'shadow' else 'canary' end;
  if platform.eval_passed(new.prompt_version_id, v_need) then
    return new;
  end if;
  if new.lane = 'active'
     and v_version = (select min(v.version) from platform.prompt_version v where v.task_key = new.task_key)
     and platform.eval_passed(new.prompt_version_id, 'gold') then
    return new;
  end if;
  raise exception 'lane % needs a passed % evaluation for prompt version %', new.lane, v_need, new.prompt_version_id
    using errcode = 'check_violation';
end $$;
create trigger prompt_route_guard before insert or update on platform.prompt_route
  for each row execute function platform.prompt_route_guard();

-- ---------------------------------------------------------------------------
-- 결정 난수. 고객사 비밀값은 소유자만 읽는다. 같은 (종류, 대상, 순번)이면 늘 같은 값이다.
create table app.tenant_seed (
  tenant_id  uuid primary key references platform.tenant (id) on delete cascade,
  secret     bytea not null check (length(secret) >= 32)
);

create or replace function app.tenant_seed_init() returns trigger
language plpgsql security definer set search_path = pg_catalog, app, ext as $$
begin
  insert into app.tenant_seed (tenant_id, secret) values (new.id, ext.gen_random_bytes(32))
  on conflict (tenant_id) do nothing;
  return null;
end $$;
create trigger tenant_seed_init after insert on platform.tenant
  for each row execute function app.tenant_seed_init();
insert into app.tenant_seed (tenant_id, secret)
select t.id, ext.gen_random_bytes(32) from platform.tenant t
on conflict (tenant_id) do nothing;

-- [0, 1)의 값. HMAC-SHA256(비밀값, '종류|대상|순번')의 앞 52비트.
create or replace function app.decision_draw(p_kind text, p_subject uuid, p_seq int)
returns double precision
language plpgsql stable security definer set search_path = pg_catalog, app, ext as $$
declare
  v_tenant uuid := app.tenant_id();
  v_secret bytea;
begin
  if v_tenant is null then
    raise exception 'tenant context is not set' using errcode = '42501';
  end if;
  if p_kind !~ '^[a-z][a-z0-9_.:]{0,60}$' then
    raise exception 'invalid decision kind %', p_kind;
  end if;
  select secret into v_secret from app.tenant_seed where tenant_id = v_tenant;
  if v_secret is null then
    raise exception 'tenant seed missing';
  end if;
  return ('x' || substr(encode(ext.hmac(convert_to(p_kind || '|' || p_subject::text || '|' || p_seq::text, 'UTF8'),
                                        v_secret, 'sha256'), 'hex'), 1, 13))::bit(52)::bigint::double precision
         / 4503599627370496.0;
end $$;

-- 이 대상에 어떤 버전을 돌릴지 정한다. 고객사 채널에 경로가 없으면 standard 채널을 쓴다.
-- 일부 적용은 decision_draw('route:<과제>', 대상, 0) < share 로 정하므로 같은 대상은 늘 같은 차선이다.
-- 그림자 버전이 있고 주 차선과 다른 버전이면 한 줄 더 돌려준다(primary = false).
create or replace function app.resolve_prompt(p_task text, p_subject uuid)
returns table (lane text, is_primary boolean, prompt_version_id uuid, provider text, model text,
               params jsonb, output_schema jsonb, content_hash text, system_prompt text)
language plpgsql stable set search_path = pg_catalog, app, platform as $$
declare
  v_tenant uuid := app.tenant_id();
  v_channel text;
  v_draw double precision;
begin
  if v_tenant is null then
    raise exception 'tenant context is not set' using errcode = '42501';
  end if;
  select t.ai_channel into v_channel from platform.tenant t where t.id = v_tenant;
  if not exists (select 1 from platform.prompt_route r where r.task_key = p_task and r.channel = v_channel and r.lane = 'active') then
    v_channel := 'standard';
  end if;
  v_draw := app.decision_draw('route:' || p_task, p_subject, 0);
  return query
  with routes as (
    select r.lane, r.share, r.prompt_version_id from platform.prompt_route r
    where r.task_key = p_task and r.channel = v_channel
  ),
  primary_lane as (
    select case when exists (select 1 from routes where routes.lane = 'canary' and v_draw < routes.share)
                then 'canary' else 'active' end as lane
  )
  select r.lane, r.lane = (select pl.lane from primary_lane pl), v.id, v.provider, v.model, v.params,
         v.output_schema, v.content_hash, v.system_prompt
  from routes r
  join platform.prompt_version v on v.id = r.prompt_version_id
  where r.lane = (select pl.lane from primary_lane pl)
     or (r.lane = 'shadow' and r.prompt_version_id is distinct from
           (select p.prompt_version_id from routes p where p.lane = (select pl.lane from primary_lane pl)))
  order by 2 desc;
end $$;

-- ---------------------------------------------------------------------------
-- 단계 실행 기록. (통화, 단계, 단계 버전, 입력 해시)의 첫 성공이 정본이다. 결과는 업무 테이블에 있고 여기에는 그 id만.
create table ai.stage_run (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  call_id        uuid not null,
  stage          text not null check (stage ~ '^[a-z][a-z0-9_]{0,40}$'),
  stage_version  int  not null check (stage_version > 0),
  input_hash     bytea not null check (length(input_hash) = 32),
  status         text not null check (status in ('running', 'ok', 'skipped', 'failed', 'refused')),
  output_ref     uuid,                       -- 업무 테이블 행의 id
  note           text check (note ~ '^[a-z0-9_.:-]{1,80}$'),   -- 코드만(건너뛴 이유, 오류 코드)
  cost_usd       numeric(12, 6) not null default 0,
  started_at     timestamptz not null default now(),
  finished_at    timestamptz,
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, call_id) references core.call (tenant_id, id)
);
create unique index stage_run_canonical on ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash)
  where status in ('ok', 'skipped', 'refused');
create index stage_run_by_call on ai.stage_run (tenant_id, call_id, started_at);

-- ---------------------------------------------------------------------------
-- 결정 기록. 코드가 내린 결정의 입력(식별자, 스냅숏 날짜, 정책 버전, 난수)과 출력.
-- 저장된 입력으로 결정 함수를 다시 돌려 같은지 보는 재현 시험의 재료다.
create table ai.decision (
  tenant_id           uuid not null references platform.tenant (id),
  id                  uuid not null default app.uuid_v7(),
  kind                text not null check (kind ~ '^[a-z][a-z0-9_.]{0,60}$'),   -- follow_up.timing, brief.plan, points.control 등
  lead_id             uuid not null,
  call_id             uuid,
  policy              text not null check (policy ~ '^[a-z][a-z0-9_.]*@[0-9]+$'),  -- 결정 함수 이름@버전
  snapshot_as_of      date,
  draw                double precision check (draw >= 0 and draw < 1),
  inputs              jsonb not null check (jsonb_typeof(inputs) = 'object'),   -- 식별자와 해시만
  output              jsonb not null,
  chosen_probability  double precision check (chosen_probability between 0 and 1),
  input_hash          bytea not null check (length(input_hash) = 32),
  created_at          timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, kind, lead_id, input_hash),
  foreign key (tenant_id, lead_id) references core.lead (tenant_id, id),
  foreign key (tenant_id, call_id) references core.call (tenant_id, id)
);

-- ---------------------------------------------------------------------------
-- 고객사 프롬프트 블록. 모델 요청 앞부분의 셋째 겹(공통 지시 → 업종 팩 → 고객사)이다.
-- 하루 한 번 정해진 시각에 만들고 그날은 바꾸지 않는다. 낮에 승인한 변경은 다음 날 반영된다(캐시 적중).
-- 목록은 id 순서로 직렬화하고 상태(active, dormant)는 넣지 않는다. 쉬는 개념이 생겨도 바이트가 바뀌지 않는다.
create table ai.prompt_block (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  kind          text not null check (kind in ('tenant_context')),
  as_of         date not null,
  content       text not null,
  content_hash  bytea not null check (length(content_hash) = 32),
  built_at      timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, kind, as_of)
);

-- 그날의 블록을 만든다. 이미 있으면 그대로 둔다(그날 고정). 만든 블록의 해시를 돌려준다.
create or replace function ai.refresh_prompt_block(p_as_of date)
returns bytea
language plpgsql set search_path = pg_catalog, ai, kb, core, app as $$
declare
  v_tenant uuid := app.tenant_id();
  v_content text;
  v_hash bytea;
begin
  if not app.is_system() then
    raise exception 'system context required' using errcode = '42501';
  end if;
  select b.content_hash into v_hash from ai.prompt_block b
  where b.tenant_id = v_tenant and b.kind = 'tenant_context' and b.as_of = p_as_of;
  if found then
    return v_hash;
  end if;
  select concat_ws(E'\n',
           '[concepts] key|type|label|description',
           (select string_agg(concat_ws('|', c.key, c.ctype, c.label, replace(c.description, E'\n', ' ')), E'\n' order by c.id)
            from kb.concept c where c.tenant_id = v_tenant and c.status in ('active', 'dormant')),
           '[facts] key|type|options|description',
           (select string_agg(concat_ws('|', f.key, f.dtype, coalesce(f.options::text, ''), replace(f.description, E'\n', ' ')),
                              E'\n' order by f.id)
            from core.custom_field_def f where f.tenant_id = v_tenant and f.extract_from_calls and f.status = 'active'),
           '[products] name|description',
           (select string_agg(concat_ws('|', p.name, replace(coalesce(p.description, ''), E'\n', ' ')), E'\n' order by p.id)
            from core.product p where p.tenant_id = v_tenant and p.active))
    into v_content;
  v_hash := sha256(convert_to(v_content, 'UTF8'));
  insert into ai.prompt_block (tenant_id, kind, as_of, content, content_hash)
  values (v_tenant, 'tenant_context', p_as_of, v_content, v_hash);
  return v_hash;
end $$;

-- 모델 호출이 쓰는 과제. 코드에서 쓰는 키는 여기 있어야 한다(ai.run의 외래키).
insert into platform.ai_task (key, description, kind) values
  ('call.transcribe',  '통화 전사',                                        'transcribe'),
  ('call.gate_b',      '짧은 통화의 질문 4개(대화 성립, 재통화, 연락 거부, 다른 사람)', 'judge'),
  ('call.comprehend',  '통화 이해: 요약, 상황, 사실, 약속, 개념 후보, 시간 칸, 코칭 근거', 'extract'),
  ('call.scan',        '전체 개념 훑기: 개념별 확률',                      'judge'),
  ('call.scan_fallback',   '전체 훑기의 대체: 판단 모델이 실패하면 같은 질문을 생성형 모델이 답한다', 'judge'),
  ('call.gate_b_fallback', '관문 B의 대체: 판단 모델이 실패하면 같은 질문을 생성형 모델이 답한다',   'judge'),
  ('call.points',      '다음 통화에서 짚을 포인트 1~3개',                  'generate')
on conflict (key) do nothing;

reset role;

call app.rls('ai.stage_run', '(select app.can_curate())', '(select app.is_system())');
call app.rls('ai.decision', '(select app.can_curate())', '(select app.is_system())');
call app.rls('ai.prompt_block', '(select app.can_curate())', '(select app.is_system())');

revoke all on app.tenant_seed from public;
revoke execute on function app.tenant_seed_init() from public;
revoke execute on function platform.prompt_route_guard(), platform.eval_passed(uuid, text) from public;
revoke execute on function platform.prompt_version_guard(), platform.question_def_guard(), platform.question_set_guard(),
                           platform.question_set_member_guard(), platform.industry_pack_guard() from public;
revoke execute on function app.decision_draw(text, uuid, int), app.resolve_prompt(text, uuid),
                           ai.refresh_prompt_block(date) from public;
grant execute on function app.decision_draw(text, uuid, int), app.resolve_prompt(text, uuid),
                          ai.refresh_prompt_block(date) to app_rw;
grant select on platform.model_price, platform.prompt_route to app_rw;
grant select, insert, update, delete on platform.model_price, platform.prompt_route, platform.eval_run to app_platform;
