-- 110_customer_card.sql
-- 고객 카드 계산. 카드는 원천에서 매번 전체를 다시 만든다(docs/design/07-build-decisions.md 4장).
--
-- 원천과 시각
--   양식   core.contact.attributes(연락처 생성 시각), core.lead.attributes(문의 접수 시각)
--   통화   ai.call_analysis.facts 중 현재 분석(통화 시작 시각). 저장할 때 이미 닫힌 목록, 형식, 근거를 거쳤다.
--   사람   ai.correction(target_type = card_fact, 수정 시각). 값이 null이면 "모름"으로 되돌린 것이다.
-- 병합
--   항목마다 가장 늦은 값이 현재 값이다. 같은 시각이면 사람 > 통화 > 양식 순이다.
--   바로 앞 값과 다르고 현재 값이 사람의 수정이 아니면 앞 값을 conflict로 함께 둔다.
--   연락처 범위 항목(entity = contact)은 모든 문의에서 모으고, 문의 범위 항목(entity = lead)은 현재 문의 것만 facts에,
--   이전 문의 것은 previous_inquiries에 둔다. 현재 문의는 연락처의 가장 최근 문의다.
--   stale_after가 있는 항목은 stale_at(관찰 시각 + 기간)을 둔다. "오래됨" 판정은 읽을 때 한다(카드가 시간에 따라 저절로 바뀌지 않게).
-- 크기
--   facts 30개 이하(항목 상한), to_ask 5, objections 8, tracks 6, commitments 5, previous_inquiries 2. 약 1,000토큰.
--   키와 개념 key만 넣고 이름표는 넣지 않는다(이름표는 고객사 고정 구획에 있다).
-- 다음 행동(확정된 재통화)은 카드에 넣지 않는다. 통화와 무관하게 바뀌므로 읽을 때 core.follow_up에서 붙인다.
-- 언제 다시 만드는가
--   통화 처리 워커가 통화 하나의 분석과 판단을 마친 뒤, 수신 처리가 문의를 만든 뒤 ai.rebuild_customer_card를 부른다.
--   사람이 카드 사실을 고치면 아래 트리거가 작업 큐(platform.job)에 customer_card.rebuild를 넣고 워커가 다시 만든다
--   (카드 쓰기는 시스템만 하므로 영업사원의 거래 안에서는 만들지 않는다).

set role app_owner;

-- p_before를 주면 그 시각 전의 원천만 쓴다(그 시각 이후의 통화, 문의, 사람 수정은 뺀다).
-- 통화를 읽을 때는 그 통화가 시작되기 전의 카드를 넣는다: 이 통화의 결과가 카드에 들어간 뒤 다시 돌려도
-- 입력이 같아 모델을 다시 부르지 않고, 나중 통화의 내용이 앞 통화의 해석에 섞이지 않는다.
create or replace function ai.build_customer_card(p_contact_id uuid, p_before timestamptz default null) returns jsonb
language sql stable as $$
with
contact as (
  select c.tenant_id, c.id, c.attributes, c.created_at
  from core.contact c
  where c.tenant_id = app.tenant_id() and c.id = p_contact_id
),
leads as (
  select l.id, l.received_at, l.status, l.closed_at, l.attributes, l.outcome_reason_id,
         row_number() over (order by l.received_at desc, l.id desc) as rn
  from core.lead l join contact c on l.tenant_id = c.tenant_id and l.contact_id = c.id
  where p_before is null or l.received_at < p_before
),
cur as (select id from leads where rn = 1),
defs as (
  select d.key, d.entity, d.dtype, d.options, d.stale_after, d.ask_rank
  from core.custom_field_def d join contact c on d.tenant_id = c.tenant_id
  where d.extract_from_calls and d.status = 'active'
),
obs as (
  select d.key, null::uuid as lead_id, 'form'::text as source, 1 as src_rank, c.created_at as at, c.id as row_id,
         null::uuid as call_id, core.normalize_field_value(d.dtype, d.options, c.attributes -> d.key) as value
  from defs d cross join contact c
  where d.entity = 'contact' and c.attributes ? d.key
  union all
  select d.key, l.id, 'form', 1, l.received_at, l.id, null::uuid,
         core.normalize_field_value(d.dtype, d.options, l.attributes -> d.key)
  from defs d join leads l on l.attributes ? d.key
  union all
  select d.key, a.lead_id, 'call', 2, k.started_at, a.id, a.call_id,
         core.normalize_field_value(d.dtype, d.options, f -> 'value')
  from leads l
  join ai.call_analysis a on a.tenant_id = (select tenant_id from contact) and a.lead_id = l.id and a.is_current
  join core.call k on k.tenant_id = a.tenant_id and k.id = a.call_id and (p_before is null or k.started_at < p_before)
  cross join lateral jsonb_array_elements(a.facts) f
  join defs d on d.key = f ->> 'key'
  union all
  select d.key, r.lead_id, 'human', 3, r.created_at, r.id, null::uuid,
         core.normalize_field_value(d.dtype, d.options, r.after -> 'value')
  from ai.correction r
  join contact c on r.tenant_id = c.tenant_id and r.target_type = 'card_fact' and r.target_id = c.id
  join defs d on d.key = r.field
  where p_before is null or r.created_at < p_before
),
scoped as (
  -- 연락처 범위 항목은 항목 하나가 한 칸, 문의 범위 항목은 (항목, 문의)가 한 칸이다.
  select o.*, d.entity, d.stale_after, case when d.entity = 'lead' then o.lead_id end as part
  from obs o join defs d on d.key = o.key
  where o.value is not null or o.source = 'human'
),
ranked as (
  select s.*, row_number() over (partition by s.key, s.part order by s.at desc, s.src_rank desc, s.row_id desc) as rn
  from scoped s
),
latest as (
  select r.*, p.value as prev_value, p.source as prev_source, p.at as prev_at
  from ranked r
  left join ranked p on p.key = r.key and p.part is not distinct from r.part and p.rn = 2
  where r.rn = 1
),
facts as (
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'key', f.key,
           'scope', f.entity,
           'value', f.value,
           'source', f.source,
           'at', f.at,
           'call_id', f.call_id,
           'stale_at', f.at + f.stale_after,
           'conflict', case when f.prev_value is not null and f.prev_value <> f.value and f.source <> 'human'
                            then jsonb_build_object('value', f.prev_value, 'source', f.prev_source, 'at', f.prev_at) end))
         order by f.key) as j
  from latest f
  where f.value is not null
    and (f.entity = 'contact' or f.lead_id = (select id from cur))
),
to_ask as (
  select jsonb_agg(key order by ask_rank, key) as j
  from (
    select d.key, d.ask_rank
    from defs d
    where d.ask_rank is not null
      and not exists (select 1 from latest f
                      where f.key = d.key and f.value is not null
                        and (f.entity = 'contact' or f.lead_id = (select id from cur)))
    order by d.ask_rank, d.key
    limit 5
  ) x
),
concept_obs as (
  select c.key, c.ctype, o.lead_id, k.started_at
  from leads l
  join ai.observation o on o.tenant_id = (select tenant_id from contact) and o.lead_id = l.id and o.is_current
  join kb.concept c on c.tenant_id = o.tenant_id and c.id = o.concept_id
  join core.call k on k.tenant_id = o.tenant_id and k.id = o.call_id
  where c.status <> 'retired' and (p_before is null or k.started_at < p_before)
),
objections as (
  select jsonb_agg(jsonb_build_object('key', key, 'last_at', last_at, 'calls', calls, 'current_lead', cur_lead)
                   order by last_at desc, key) as j
  from (
    select key, max(started_at) as last_at, count(*) as calls,
           bool_or(lead_id = (select id from cur)) as cur_lead
    from concept_obs where ctype = 'objection'
    group by key
    order by max(started_at) desc, key
    limit 8
  ) x
),
tracks as (
  select jsonb_agg(jsonb_build_object('key', key, 'last_at', last_at, 'times', times) order by last_at desc, key) as j
  from (
    select key, max(started_at) as last_at, count(*) as times
    from concept_obs where ctype = 'talk_track' and lead_id = (select id from cur)
    group by key
    order by max(started_at) desc, key
    limit 6
  ) x
),
commitments as (
  select jsonb_agg(jsonb_build_object('by', by, 'what', what, 'slot', slot, 'call_id', call_id, 'at', at) order by at desc, ord) as j
  from (
    select e ->> 'by' as by, e ->> 'what' as what, e -> 'slot' as slot, a.call_id, k.started_at as at, t.ord
    from ai.call_analysis a
    join core.call k on k.tenant_id = a.tenant_id and k.id = a.call_id
    cross join lateral jsonb_array_elements(a.commitments) with ordinality t(e, ord)
    where a.tenant_id = (select tenant_id from contact) and a.lead_id = (select id from cur) and a.is_current
      and (p_before is null or k.started_at < p_before)
    order by k.started_at desc, t.ord
    limit 5
  ) x
),
previous as (
  select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'lead_id', l.id,
           'received_at', l.received_at,
           'status', l.status,
           'closed_at', l.closed_at,
           'outcome_reason', (select c.key from kb.concept c where c.tenant_id = (select tenant_id from contact) and c.id = l.outcome_reason_id),
           'facts', (select jsonb_agg(jsonb_build_object('key', f.key, 'value', f.value) order by f.key)
                     from latest f where f.entity = 'lead' and f.lead_id = l.id and f.value is not null)))
         order by l.rn) as j
  from leads l
  where l.rn between 2 and 3
)
select case when exists (select 1 from contact) then jsonb_strip_nulls(jsonb_build_object(
  'v', 1,
  'contact_id', (select id from contact),
  'current_lead_id', (select id from cur),
  'lead_count', (select count(*) from leads),
  'facts', coalesce((select j from facts), '[]'),
  'to_ask', coalesce((select j from to_ask), '[]'),
  'objections', coalesce((select j from objections), '[]'),
  'tracks', coalesce((select j from tracks), '[]'),
  'commitments', coalesce((select j from commitments), '[]'),
  'previous_inquiries', coalesce((select j from previous), '[]'))) end
$$;

-- 카드를 다시 만들어 저장한다. 내용이 같으면 아무것도 바꾸지 않고 false를 돌려준다.
create or replace function ai.rebuild_customer_card(p_contact_id uuid) returns boolean
language plpgsql as $$
declare
  v_tenant uuid := app.tenant_id();
  v_card   jsonb;
  v_hash   bytea;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '고객 카드는 시스템 작업만 만든다' using errcode = 'insufficient_privilege';
  end if;
  v_card := ai.build_customer_card(p_contact_id);
  if v_card is null then
    return false;
  end if;
  v_hash := sha256(convert_to(v_card::text, 'UTF8'));
  insert into ai.customer_card as k (tenant_id, contact_id, card, content_hash)
  values (v_tenant, p_contact_id, v_card, v_hash)
  on conflict (tenant_id, contact_id) do update
    set card = excluded.card, content_hash = excluded.content_hash, version = k.version + 1, built_at = now()
    where k.content_hash <> excluded.content_hash;
  return found;
end $$;

-- 사람이 카드 사실을 고치면 다시 만들기를 작업 큐에 넣는다. 큐에는 식별자만 들어간다.
-- 행은 이미 RLS를 통과했으므로(tenant_id = 컨텍스트의 고객사) 그 tenant_id로 넣는다.
create or replace function ai.correction_card_dirty() returns trigger
language plpgsql security definer set search_path = pg_catalog, ai, platform as $$
begin
  if new.target_type = 'card_fact' then
    perform platform.enqueue_job_for(new.tenant_id, 'customer_card.rebuild', 'contact', new.target_id, now());
  end if;
  return null;
end $$;
create trigger correction_card_dirty after insert on ai.correction
  for each row execute function ai.correction_card_dirty();

reset role;

-- 트리거 함수는 실행 권한 없이도 트리거로 돈다. 직접 부를 수 없게 닫는다.
revoke execute on function ai.correction_card_dirty() from public;
