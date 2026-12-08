-- 200_industry_pack.sql
-- 고객사 개설 때 업종 팩(platform.industry_pack)의 기본 지식을 고객사로 복사한다(docs/design/01-architecture.md 8장).
-- 복사한 뒤로는 고객사의 것이다. 다시 불러도 이미 있는 것은 건드리지 않는다(같은 키는 넘긴다).
--
-- 팩의 content 형식(prompts/packs/<key>.json이 원본이고 등록기가 넣는다):
--   prompt_layer      모델 호출의 두 번째 시스템 겹(업종 지식). 복사하지 않고 호출 때 팩에서 읽는다
--   priors            {connect_rate, won_rate, advanced_rate} 고객사 기준선의 출발값(kb.tenant_prior)
--   concepts          [{ctype, key, label, description, leaks_outcome?}]          → kb.concept (active)
--   fields            [{entity, key, label, dtype, options?, description, extract_from_calls?, ask_rank?, stale_after?}]
--                                                                                  → core.custom_field_def
--   playbook          {name, sections: [{key, title, body, concepts: [키]}]}        → kb.playbook + 버전 1(초안)
--   follow_up_policy  {max_rounds, min_gap, max_gap, default_gaps, call_hours, auto_close_after, min_attempts, retry_gaps}
--                                                                                  → core.follow_up_policy(고객사 기본)
-- 플레이북은 초안으로 넣는다. 영업 지식은 리더가 확정한다(R4): 리더가 확인하고 승인해야 브리프와 코칭에 쓰인다.

set role app_owner;

create or replace function app.apply_industry_pack() returns jsonb
language plpgsql set search_path = pg_catalog, app, platform, kb, core as $$
declare
  v_tenant    uuid := app.tenant_id();
  v_key       text;
  v_version   int;
  v_content   jsonb;
  v_concepts  int := 0;
  v_fields    int := 0;
  v_pb_name   text;
  v_pb_id     uuid;
  v_pv_id     uuid;
  v_sections  jsonb;
  v_policy    jsonb;
  v_made_pol  boolean := false;
begin
  if not app.is_system() then
    raise exception 'system context required' using errcode = '42501';
  end if;
  select t.industry_pack_key into v_key from platform.tenant t where t.id = v_tenant;
  select p.version, p.content into v_version, v_content
  from platform.industry_pack p where p.key = v_key and p.status = 'active'
  order by p.version desc limit 1;
  if v_content is null then
    raise exception 'tenant has no active industry pack (%)', coalesce(v_key, 'none') using errcode = 'no_data_found';
  end if;

  -- 1. 개념
  insert into kb.concept (tenant_id, ctype, key, label, description, origin, leaks_outcome)
  select v_tenant, c ->> 'ctype', c ->> 'key', c ->> 'label', coalesce(c ->> 'description', ''), 'pack',
         coalesce((c ->> 'leaks_outcome')::boolean, false)
  from jsonb_array_elements(coalesce(v_content -> 'concepts', '[]')) c
  on conflict (tenant_id, ctype, key) do nothing;
  get diagnostics v_concepts = row_count;

  -- 2. 항목(사실 목록과 양식 항목)
  insert into core.custom_field_def (tenant_id, entity, key, label, dtype, options, description, extract_from_calls,
                                     ask_rank, stale_after)
  select v_tenant, f ->> 'entity', f ->> 'key', f ->> 'label', f ->> 'dtype', f -> 'options',
         coalesce(f ->> 'description', ''), coalesce((f ->> 'extract_from_calls')::boolean, false),
         (f ->> 'ask_rank')::smallint, (f ->> 'stale_after')::interval
  from jsonb_array_elements(coalesce(v_content -> 'fields', '[]')) f
  where not exists (select 1 from core.custom_field_def d
                    where d.tenant_id = v_tenant and d.key = f ->> 'key' and d.status = 'active')
  on conflict (tenant_id, entity, key) do nothing;
  get diagnostics v_fields = row_count;

  -- 3. 플레이북(고객사 공통, 같은 이름이 없을 때만). 항목의 개념 키를 이 고객사의 개념 id로 바꾼다.
  v_pb_name := v_content #>> '{playbook,name}';
  if v_pb_name is not null and not exists (
       select 1 from kb.playbook b where b.tenant_id = v_tenant and b.name = v_pb_name and b.product_id is null) then
    select coalesce(jsonb_agg(jsonb_build_object(
             'key', s ->> 'key', 'title', s ->> 'title', 'body', coalesce(s ->> 'body', ''),
             'concept_ids', coalesce((select jsonb_agg(c.id::text order by k.ord)
                                      from jsonb_array_elements_text(coalesce(s -> 'concepts', '[]')) with ordinality k(key, ord)
                                      join kb.concept c on c.tenant_id = v_tenant and c.key = k.key), '[]'))
             order by o.ord), '[]')
      into v_sections
    from jsonb_array_elements(coalesce(v_content #> '{playbook,sections}', '[]')) with ordinality o(s, ord);
    insert into kb.playbook (tenant_id, name) values (v_tenant, v_pb_name) returning id into v_pb_id;
    insert into kb.playbook_version (tenant_id, playbook_id, version, sections, change_summary)
    values (v_tenant, v_pb_id, 1, v_sections, 'industry pack ' || v_key || '@' || v_version)
    returning id into v_pv_id;
  end if;

  -- 4. 재통화 정책(고객사 기본 정책이 없을 때만)
  v_policy := v_content -> 'follow_up_policy';
  if v_policy is not null and not exists (
       select 1 from core.follow_up_policy p where p.tenant_id = v_tenant and p.product_id is null and p.active) then
    insert into core.follow_up_policy (tenant_id, max_rounds, min_gap, max_gap, default_gaps, call_hours, auto_close_after,
                                       min_attempts, retry_gaps)
    values (v_tenant,
            coalesce((v_policy ->> 'max_rounds')::int, 3),
            coalesce((v_policy ->> 'min_gap')::interval, interval '2 hours'),
            coalesce((v_policy ->> 'max_gap')::interval, interval '30 days'),
            coalesce(v_policy -> 'default_gaps', '["1 day", "3 days", "7 days"]'),
            coalesce(v_policy -> 'call_hours', '{"start": "09:00", "end": "20:00", "days": [1, 2, 3, 4, 5]}'),
            coalesce((v_policy ->> 'auto_close_after')::interval, interval '45 days'),
            coalesce((v_policy ->> 'min_attempts')::int, 3),
            coalesce(v_policy -> 'retry_gaps', '["2 hours", "4 hours", "1 day"]'));
    v_made_pol := true;
  end if;

  return jsonb_build_object('pack', v_key || '@' || v_version, 'concepts', v_concepts, 'fields', v_fields,
                            'playbook_version_id', v_pv_id, 'follow_up_policy', v_made_pol);
end $$;

reset role;

revoke execute on function app.apply_industry_pack() from public;
grant execute on function app.apply_industry_pack() to app_rw;
