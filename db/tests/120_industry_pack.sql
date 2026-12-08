-- 120_industry_pack.sql
-- 고객사 개설 때 업종 팩을 복사한다: 개념, 항목, 플레이북(초안), 재통화 정책. 다시 불러도 바뀌지 않는다.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.industry_pack (key, version, title, content, status) values
  ('pack_test', 1, '시험 팩(옛 버전)', '{"concepts": [{"ctype": "objection", "key": "old_only", "label": "옛 개념"}]}', 'retired'),
  ('pack_test', 2, '시험 팩', '{
     "prompt_layer": "시험 업종 지식",
     "concepts": [
       {"ctype": "objection", "key": "price_high", "label": "가격 부담", "description": "가격이 부담된다고 말함"},
       {"ctype": "talk_track", "key": "value_reframe", "label": "가치로 다시 보기", "description": "가격을 얻는 것과 견줌"},
       {"ctype": "buying_signal", "key": "asks_schedule", "label": "일정 질문"}],
     "fields": [
       {"entity": "lead", "key": "budget", "label": "예산", "dtype": "number", "description": "원 단위", "extract_from_calls": true, "ask_rank": 1},
       {"entity": "lead", "key": "timeline", "label": "희망 시기", "dtype": "text", "extract_from_calls": true, "stale_after": "60 days"}],
     "playbook": {"name": "기본 통화 흐름", "sections": [
       {"key": "needs", "title": "필요 확인", "body": "왜 문의했는지 묻는다"},
       {"key": "price", "title": "가격 응대", "body": "얻는 것과 견준다", "concepts": ["price_high", "value_reframe"]}]},
     "follow_up_policy": {"max_rounds": 4, "min_gap": "3 hours", "call_hours": {"start": "10:00", "end": "19:00", "days": [1, 2, 3, 4, 5, 6]}}
   }', 'active'),
  ('pack_other', 1, '다른 팩', '{"concepts": []}', 'draft');
insert into platform.tenant (id, slug, name, status, industry_pack_key) values
  ('f9000000-0000-0000-0000-000000000001', 'tenant-pack-1', '팩 시험 1', 'active', 'pack_test'),
  ('f9000000-0000-0000-0000-000000000002', 'tenant-pack-2', '팩 시험 2', 'active', 'pack_other');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000009a1', 'sub-pack-leader', '팩 리더');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f9000000-0000-0000-0000-000000000001', 'f9000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000009a1', 'leader', '리더');

set role t_api;

-- 시스템 컨텍스트만 부른다
begin;
select pg_temp.enter('f9000000-0000-0000-0000-000000000001', 'f9000000-0000-0000-0000-0000000000a1', 'leader');
do $$
begin
  begin
    perform app.apply_industry_pack();
    raise exception '리더 컨텍스트에서 팩을 복사함';
  exception when insufficient_privilege then
    -- 함수의 시스템 확인이 막아야 한다(RLS가 대신 막은 것이면 확인이 빠진 것)
    if sqlerrm <> 'system context required' then
      raise exception '시스템 확인이 아닌 곳에서 막힘: %', sqlerrm;
    end if;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f9000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare
  r jsonb := app.apply_industry_pack();
  v_sections jsonb;
  v_price uuid := (select id from kb.concept where key = 'price_high');
  v_value uuid := (select id from kb.concept where key = 'value_reframe');
begin
  if r ->> 'pack' <> 'pack_test@2' or (r ->> 'concepts')::int <> 3 or (r ->> 'fields')::int <> 2
     or r ->> 'playbook_version_id' is null or (r ->> 'follow_up_policy')::boolean is not true then
    raise exception '복사 결과가 틀림: %', r;
  end if;
  if exists (select 1 from kb.concept where key = 'old_only') then
    raise exception '은퇴한 팩 버전을 읽음';
  end if;
  if (select count(*) from kb.concept where origin = 'pack' and status = 'active') <> 3 then
    raise exception '개념이 팩 출처, active로 들어가지 않음';
  end if;
  select v.sections into v_sections from kb.playbook_version v where v.id = (r ->> 'playbook_version_id')::uuid;
  if (select status from kb.playbook_version where id = (r ->> 'playbook_version_id')::uuid) <> 'draft' then
    raise exception '플레이북이 리더 승인 없이 active로 들어감';
  end if;
  if v_sections -> 1 -> 'concept_ids' <> jsonb_build_array(v_price::text, v_value::text)
     or v_sections -> 0 -> 'concept_ids' <> '[]' or v_sections -> 0 ->> 'title' <> '필요 확인' then
    raise exception '플레이북 항목의 개념 연결이 틀림: %', v_sections;
  end if;
  if (select (extract_from_calls, ask_rank, stale_after) from core.custom_field_def where key = 'budget')
       is distinct from (true, 1::smallint, null::interval)
     or (select stale_after from core.custom_field_def where key = 'timeline') <> interval '60 days' then
    raise exception '항목 복사가 틀림';
  end if;
  if (select (max_rounds, min_gap, max_gap, call_hours ->> 'start') from core.follow_up_policy where active)
       is distinct from (4, interval '3 hours', interval '30 days', '10:00'::text) then
    raise exception '재통화 정책 복사가 틀림(빠진 값은 기본값)';
  end if;
  -- 다시 불러도 바뀌지 않는다
  r := app.apply_industry_pack();
  if (r ->> 'concepts')::int <> 0 or (r ->> 'fields')::int <> 0 or r ->> 'playbook_version_id' is not null
     or (r ->> 'follow_up_policy')::boolean then
    raise exception '두 번째 복사가 무엇인가 바꿈: %', r;
  end if;
  if (select count(*) from kb.playbook) <> 1 or (select count(*) from core.follow_up_policy) <> 1 then
    raise exception '두 번째 복사가 플레이북이나 정책을 더 만듦';
  end if;
end $$;
commit;

-- active 버전이 없는 팩
begin;
select pg_temp.enter('f9000000-0000-0000-0000-000000000002', null, 'system');
do $$
begin
  begin
    perform app.apply_industry_pack();
    raise exception 'active 버전이 없는 팩을 복사함';
  exception when no_data_found then null;
  end;
  if exists (select 1 from kb.concept) then
    raise exception '다른 고객사의 개념이 보임';
  end if;
end $$;
commit;

reset role;
