-- 030_customer_card.sql
-- 고객 카드: 닫힌 사실 목록, 저장 전 정리(목록, 형식, 근거), 병합 규칙, 재문의 승계, 열람 범위, 무변경 갱신 생략.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status) values
  ('d0000000-0000-0000-0000-000000000001', 'tenant-d', 'D사', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000000d1', 'sub-d-rep1', 'D 영업1'),
  ('00000000-0000-0000-0000-0000000000d2', 'sub-d-rep2', 'D 영업2'),
  ('00000000-0000-0000-0000-0000000000d3', 'sub-d-rep3', 'D 영업3');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000d1', 'rep', 'D 영업1'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000d2', 'rep', 'D 영업2'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000d3', 'rep', 'D 영업3');

insert into core.custom_field_def (tenant_id, entity, key, label, dtype, options, extract_from_calls, description, stale_after, ask_rank) values
  ('d0000000-0000-0000-0000-000000000001', 'lead',    'budget',         '예산',     'number', null, true, '이번 구매의 예산(만 원)', null, 2),
  ('d0000000-0000-0000-0000-000000000001', 'contact', 'decision_maker', '결정권자', 'text',   null, true, '구매를 결정하는 사람', '180 days', 1),
  ('d0000000-0000-0000-0000-000000000001', 'lead',    'timing',         '시기',     'select', '["this_month", "next_quarter", "undecided"]', true, '구매 예정 시기', '30 days', null),
  ('d0000000-0000-0000-0000-000000000001', 'contact', 'current_vendor', '지금 쓰는 곳', 'text', null, true, '지금 쓰는 업체', null, null),
  ('d0000000-0000-0000-0000-000000000001', 'lead',    'interest',       '관심 상품', 'multiselect', '["a", "b", "c"]', true, '관심을 보인 상품', null, 3);

-- 닫힌 목록의 규칙
do $$
begin
  begin
    insert into core.custom_field_def (tenant_id, entity, key, label, dtype, is_pii, extract_from_calls)
    values ('d0000000-0000-0000-0000-000000000001', 'contact', 'home_address', '주소', 'text', true, true);
    raise exception '개인정보 항목을 추출 대상으로 둘 수 있음';
  exception when check_violation then null;
  end;
  begin
    insert into core.custom_field_def (tenant_id, entity, key, label, dtype, extract_from_calls)
    values ('d0000000-0000-0000-0000-000000000001', 'contact', 'budget', '예산(연락처)', 'number', true);
    raise exception '같은 사실 키가 문의와 연락처에 함께 있음';
  exception when unique_violation then null;
  end;
  begin
    insert into core.custom_field_def (tenant_id, entity, key, label, dtype, extract_from_calls)
    select 'd0000000-0000-0000-0000-000000000001', 'lead', 'extra_' || i, '추가 ' || i, 'text', true
    from generate_series(1, 26) i;   -- 5 + 26 = 31
    raise exception '사실 항목을 30개 넘게 둘 수 있음';
  exception when check_violation then null;
  end;
end $$;

-- 연락처 X: 옛 문의 L1(영업2, 실패로 종결)과 새 문의 L2(영업1, 진행 중).
insert into core.contact (tenant_id, id, attributes, created_at) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000c01', '{"decision_maker": "본인"}', '2026-10-01 09:00+09');
insert into core.lead (tenant_id, id, contact_id, received_at, status, assigned_membership_id, assigned_at, closed_at, attributes) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000101', 'd0000000-0000-0000-0000-000000000c01',
   '2026-10-01 09:00+09', 'lost', 'd0000000-0000-0000-0000-0000000000a2', '2026-10-01 09:01+09', '2026-10-20 09:00+09', '{"budget": 100}'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000102', 'd0000000-0000-0000-0000-000000000c01',
   '2026-11-25 09:00+09', 'in_progress', 'd0000000-0000-0000-0000-0000000000a1', '2026-11-25 09:01+09', null, '{"budget": "250"}');
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, conversation_class, round_no) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000201', 'd0000000-0000-0000-0000-000000000101', 'd0000000-0000-0000-0000-0000000000a2', '2026-10-02 10:00+09', true, 'conversation', 1),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000202', 'd0000000-0000-0000-0000-000000000102', 'd0000000-0000-0000-0000-0000000000a1', '2026-11-26 10:00+09', true, 'conversation', 1);
insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000301', 'd0000000-0000-0000-0000-000000000201', 'd0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', '\x00', 20),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000302', 'd0000000-0000-0000-0000-000000000202', 'd0000000-0000-0000-0000-000000000102', 'x', 'x', 'r1', '\x00', 20);
insert into kb.concept (tenant_id, id, ctype, key, label) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000c1', 'objection',  'price',   '가격'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000c2', 'talk_track', 'reframe', '가치 환기');

-- 통화 분석. 목록에 없는 키, 형식이 틀린 값, 근거가 없는 항목은 저장 전에 버려진다.
insert into ai.call_analysis (tenant_id, id, call_id, lead_id, transcript_id, summary, facts) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000401', 'd0000000-0000-0000-0000-000000000201',
   'd0000000-0000-0000-0000-000000000101', 'd0000000-0000-0000-0000-000000000301', '1차 요약',
   '[{"key": "decision_maker", "value": "배우자", "evidence": [{"from_seq": 3, "to_seq": 4}]},
     {"key": "budget", "value": 120, "evidence": [{"from_seq": 5, "to_seq": 5}]},
     {"key": "xyz", "value": "?", "evidence": [{"from_seq": 1, "to_seq": 1}]},
     {"key": "timing", "value": "next_quarter", "evidence": [{"from_seq": 6, "to_seq": 7}]}]');
insert into ai.call_analysis (tenant_id, id, call_id, lead_id, transcript_id, summary, facts, commitments, callback_slot) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000402', 'd0000000-0000-0000-0000-000000000202',
   'd0000000-0000-0000-0000-000000000102', 'd0000000-0000-0000-0000-000000000302', '2차 요약',
   '[{"key": "budget", "value": "300", "evidence": [{"from_seq": 2, "to_seq": 2}]},
     {"key": "timing", "value": "soon", "evidence": [{"from_seq": 3, "to_seq": 3}]},
     {"key": "current_vendor", "value": "다른 업체", "evidence": [{"from_seq": 99, "to_seq": 99}]},
     {"key": "decision_maker", "value": "대표", "evidence": [{"from_seq": 4, "to_seq": 4}]}]',
   '[{"by": "rep", "what": "견적서 보내기", "slot": {"day": {"kind": "period", "period": "weekend"}, "part": "any", "time": null, "approx": true},
      "evidence": [{"from_seq": 8, "to_seq": 9}]},
     {"by": "rep", "what": "", "slot": null, "evidence": [{"from_seq": 1, "to_seq": 1}]}]',
   '{"slot": {"day": {"kind": "weekday", "weekday": 4, "week": "this"}, "part": "afternoon", "time": {"hour": 3, "minute": 0}, "approx": true},
     "evidence": [{"from_seq": 10, "to_seq": 10}]}');

do $$
declare a record;
begin
  select * into a from ai.call_analysis where id = 'd0000000-0000-0000-0000-000000000401';
  if jsonb_array_length(a.facts) is distinct from 3 or a.drop_counts is distinct from '{"unknown_key": 1}' then
    raise exception '1차 분석의 사실 정리가 틀림: % %', a.facts, a.drop_counts;
  end if;
  select * into a from ai.call_analysis where id = 'd0000000-0000-0000-0000-000000000402';
  if a.facts is distinct from '[{"key": "budget", "value": 300, "evidence": [{"to_seq": 2, "from_seq": 2}]},
                  {"key": "decision_maker", "value": "대표", "evidence": [{"to_seq": 4, "from_seq": 4}]}]'::jsonb then
    raise exception '2차 분석의 사실 정리가 틀림(형식 맞춤, 키 순서): %', a.facts;
  end if;
  if a.drop_counts is distinct from '{"invalid_value": 1, "no_evidence": 2}' then
    raise exception '버린 항목 수가 틀림: %', a.drop_counts;
  end if;
  if jsonb_array_length(a.commitments) is distinct from 1 or a.callback_slot is null then
    raise exception '약속과 재연락 희망 정리가 틀림: % %', a.commitments, a.callback_slot;
  end if;
end $$;

insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source, evidence) values
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000201', 'd0000000-0000-0000-0000-000000000101', 'd0000000-0000-0000-0000-0000000000c1', 'd0000000-0000-0000-0000-000000000301', 'llm', '[{"from_seq": 2, "to_seq": 3}]'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000202', 'd0000000-0000-0000-0000-000000000102', 'd0000000-0000-0000-0000-0000000000c1', 'd0000000-0000-0000-0000-000000000302', 'llm', '[{"from_seq": 5, "to_seq": 6}]'),
  ('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000202', 'd0000000-0000-0000-0000-000000000102', 'd0000000-0000-0000-0000-0000000000c2', 'd0000000-0000-0000-0000-000000000302', 'llm', '[{"from_seq": 7, "to_seq": 7}]');

-- 영업사원 1이 이번 문의를 보며 예산을 고친다(카드 사실 수정은 아웃박스에 다시 만들기 사건을 남긴다).
begin;
set local role t_api;
select pg_temp.enter('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a1', 'rep');
insert into ai.correction (tenant_id, target_type, target_id, lead_id, field, before, after, membership_id) values
  ('d0000000-0000-0000-0000-000000000001', 'card_fact', 'd0000000-0000-0000-0000-000000000c01',
   'd0000000-0000-0000-0000-000000000102', 'budget', '{"value": 300}', '{"value": 280}', 'd0000000-0000-0000-0000-0000000000a1');
commit;
do $$
begin
  if (select count(*) from platform.job
      where tenant_id = 'd0000000-0000-0000-0000-000000000001' and kind = 'customer_card.rebuild'
        and subject_type = 'contact' and subject_id = 'd0000000-0000-0000-0000-000000000c01'
        and status = 'queued') is distinct from 1 then
    raise exception '카드 사실 수정이 다시 만들기 사건을 남기지 않음';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 카드 계산(시스템)
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('d0000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare
  c jsonb;
  b jsonb;
  f jsonb;
  k record;
begin
  if not ai.rebuild_customer_card('d0000000-0000-0000-0000-000000000c01') then
    raise exception '처음 만든 카드가 저장되지 않음';
  end if;
  select * into k from ai.customer_card where contact_id = 'd0000000-0000-0000-0000-000000000c01';
  c := k.card;

  if c ->> 'current_lead_id' is distinct from 'd0000000-0000-0000-0000-000000000102' or (c ->> 'lead_count')::int is distinct from 2 then
    raise exception '현재 문의가 틀림: %', c;
  end if;

  -- 예산: 이번 문의의 양식 250 -> 통화 300 -> 사람 280. 사람의 수정이 현재 값이고 충돌 표시는 없다.
  select e into f from jsonb_array_elements(c -> 'facts') e where e ->> 'key' = 'budget';
  if f -> 'value' is distinct from '280' or f ->> 'source' is distinct from 'human' or f ? 'conflict' or f ->> 'scope' is distinct from 'lead' then
    raise exception '예산 병합이 틀림: %', f;
  end if;

  -- 결정권자: 연락처 범위. 양식 "본인" -> 옛 문의 통화 "배우자" -> 새 문의 통화 "대표". 바로 앞 값과 달라 충돌 표시.
  select e into f from jsonb_array_elements(c -> 'facts') e where e ->> 'key' = 'decision_maker';
  if f ->> 'value' is distinct from '대표' or f #>> '{conflict,value}' is distinct from '배우자' or f ->> 'scope' is distinct from 'contact' then
    raise exception '결정권자 병합이 틀림(연락처 범위 승계, 충돌 표시): %', f;
  end if;
  if (f ->> 'stale_at')::timestamptz is distinct from (f ->> 'at')::timestamptz + interval '180 days' then
    raise exception '오래됨 기준 시각이 틀림: %', f;
  end if;

  -- 시기: 이번 문의 값은 형식이 틀려 버려졌다. 옛 문의 값은 현재 사실이 아니라 이전 문의에 있다.
  if exists (select 1 from jsonb_array_elements(c -> 'facts') e where e ->> 'key' in ('timing', 'current_vendor')) then
    raise exception '버려졌거나 이전 문의의 사실이 현재 사실에 들어감: %', c -> 'facts';
  end if;
  if c -> 'previous_inquiries' is distinct from jsonb_build_array(jsonb_build_object(
       'lead_id', 'd0000000-0000-0000-0000-000000000101',
       'received_at', '2026-10-01T00:00:00+00:00'::timestamptz,
       'status', 'lost',
       'closed_at', '2026-10-20T00:00:00+00:00'::timestamptz,
       'facts', '[{"key": "budget", "value": 120}, {"key": "timing", "value": "next_quarter"}]'::jsonb)) then
    raise exception '이전 문의가 틀림: %', c -> 'previous_inquiries';
  end if;

  if c -> 'to_ask' is distinct from '["interest"]' then
    raise exception '확인할 것이 틀림: %', c -> 'to_ask';
  end if;
  if c -> 'objections' -> 0 ->> 'key' is distinct from 'price' or (c -> 'objections' -> 0 ->> 'calls')::int is distinct from 2
     or (c -> 'objections' -> 0 ->> 'current_lead')::boolean is not true then
    raise exception '반론 요약이 틀림: %', c -> 'objections';
  end if;
  if c -> 'tracks' -> 0 ->> 'key' is distinct from 'reframe' or jsonb_array_length(c -> 'commitments') is distinct from 1 then
    raise exception '화법이나 약속 요약이 틀림: % %', c -> 'tracks', c -> 'commitments';
  end if;

  -- 같은 원천이면 같은 카드다. 다시 만들어도 바뀌지 않는다.
  if ai.build_customer_card('d0000000-0000-0000-0000-000000000c01') is distinct from c then
    raise exception '같은 원천에서 다른 카드가 나옴';
  end if;
  if ai.rebuild_customer_card('d0000000-0000-0000-0000-000000000c01') is not false then
    raise exception '내용이 같은데 카드를 다시 씀';
  end if;
  if (select version from ai.customer_card where contact_id = 'd0000000-0000-0000-0000-000000000c01') is distinct from 1 then
    raise exception '무변경인데 판 번호가 오름';
  end if;

  -- 통화 202가 시작되기 전의 카드(그 통화를 읽을 때의 입력): 그 통화의 사실, 반론, 약속과 그 뒤의 사람 수정이 빠진다.
  b := ai.build_customer_card('d0000000-0000-0000-0000-000000000c01', '2026-11-26 10:00+09');
  select e into f from jsonb_array_elements(b -> 'facts') e where e ->> 'key' = 'budget';
  if f ->> 'source' is distinct from 'form' or f -> 'value' is distinct from '250' then
    raise exception '통화 전 카드에 그 통화나 뒤의 수정이 들어감: %', f;
  end if;
  if (b -> 'objections' -> 0 ->> 'calls')::int is distinct from 1 or jsonb_array_length(b -> 'commitments') <> 0 then
    raise exception '통화 전 카드의 반론이나 약속이 틀림: % %', b -> 'objections', b -> 'commitments';
  end if;
  if ai.build_customer_card('d0000000-0000-0000-0000-000000000c01', '2026-11-26 10:00+09') is distinct from b then
    raise exception '같은 기준 시각에서 다른 카드가 나옴';
  end if;
  -- 첫 문의 전에는 문의가 없다.
  if (ai.build_customer_card('d0000000-0000-0000-0000-000000000c01', '2026-09-01') ->> 'lead_count')::int <> 0 then
    raise exception '기준 시각 뒤의 문의가 들어감';
  end if;
end $$;
commit;

-- 원천이 바뀌면 판 번호가 오른다(사람이 결정권자를 확인).
insert into ai.correction (tenant_id, target_type, target_id, lead_id, field, after, membership_id) values
  ('d0000000-0000-0000-0000-000000000001', 'card_fact', 'd0000000-0000-0000-0000-000000000c01',
   'd0000000-0000-0000-0000-000000000102', 'decision_maker', '{"value": "대표"}', 'd0000000-0000-0000-0000-0000000000a1');
begin;
set local role t_api;
select pg_temp.enter('d0000000-0000-0000-0000-000000000001', null, 'system');
do $$
declare f jsonb;
begin
  if not ai.rebuild_customer_card('d0000000-0000-0000-0000-000000000c01') then
    raise exception '원천이 바뀌었는데 카드가 그대로임';
  end if;
  select e into f from ai.customer_card k, jsonb_array_elements(k.card -> 'facts') e
  where k.contact_id = 'd0000000-0000-0000-0000-000000000c01' and e ->> 'key' = 'decision_maker';
  if f ->> 'source' is distinct from 'human' or f ? 'conflict' then
    raise exception '사람이 확인하면 충돌 표시가 풀려야 함: %', f;
  end if;
  if (select version from ai.customer_card where contact_id = 'd0000000-0000-0000-0000-000000000c01') is distinct from 2 then
    raise exception '판 번호가 오르지 않음';
  end if;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 열람 범위: 새 담당자는 카드는 보지만 옛 문의의 통화는 못 본다. 관계없는 영업사원은 카드도 못 본다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  if (select count(*) from ai.customer_card) is distinct from 1 then raise exception '새 담당자가 카드를 못 봄'; end if;
  if exists (select 1 from core.call where lead_id = 'd0000000-0000-0000-0000-000000000101') then
    raise exception '새 담당자가 옛 문의의 통화를 봄';
  end if;
  if exists (select 1 from ai.call_analysis where lead_id = 'd0000000-0000-0000-0000-000000000101') then
    raise exception '새 담당자가 옛 문의의 통화 분석을 봄';
  end if;
  begin
    perform ai.rebuild_customer_card('d0000000-0000-0000-0000-000000000c01');
    raise exception '영업사원이 카드를 다시 만들 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

begin;
set local role t_api;
select pg_temp.enter('d0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-0000000000a3', 'rep');
do $$
begin
  if (select count(*) from ai.customer_card) is distinct from 0 then raise exception '관계없는 영업사원이 카드를 봄'; end if;
end $$;
rollback;
