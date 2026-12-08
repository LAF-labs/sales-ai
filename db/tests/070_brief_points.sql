-- 070_brief_points.sql
-- 짚을 포인트의 정리, 확인 카드의 답(사람만, 본인으로), 브리프의 출처 규칙, 도움 됨 표시.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status) values
  ('f3000000-0000-0000-0000-000000000001', 'tenant-brief-1', '브리프 시험 1', 'active');
insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000003a1', 'sub-brief-rep1', '브리프 영업1'),
  ('00000000-0000-0000-0000-0000000003a2', 'sub-brief-rep2', '브리프 영업2'),
  ('00000000-0000-0000-0000-0000000003a3', 'sub-brief-leader', '브리프 리더');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000003a1', 'rep', '영업1'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000003a2', 'rep', '영업2'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000003a3', 'leader', '리더');
insert into core.contact (tenant_id, id) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0001-000000000001'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0001-000000000002');
insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 'f3000000-0000-0000-0001-000000000001',
   'in_progress', 'f3000000-0000-0000-0000-0000000000a1', now()),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000002', 'f3000000-0000-0000-0001-000000000002',
   'in_progress', 'f3000000-0000-0000-0000-0000000000a2', now());
insert into core.lead_assignment (tenant_id, lead_id, membership_id) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 'f3000000-0000-0000-0000-0000000000a1'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000002', 'f3000000-0000-0000-0000-0000000000a2');
insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, conversation_class, round_no) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000001', 'f3000000-0000-0000-0002-000000000001',
   'f3000000-0000-0000-0000-0000000000a1', now(), true, 'conversation', 1),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000002', 'f3000000-0000-0000-0002-000000000002',
   'f3000000-0000-0000-0000-0000000000a2', now(), true, 'conversation', 1);
insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc, segment_count) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0004-000000000001', 'f3000000-0000-0000-0003-000000000001',
   'f3000000-0000-0000-0002-000000000001', 'fake', 'fake', 'r1', '\x00', 40);
insert into kb.concept (tenant_id, ctype, key, label, status) values
  ('f3000000-0000-0000-0000-000000000001', 'objection', 'price_high', '가격 부담', 'active'),
  ('f3000000-0000-0000-0000-000000000001', 'need', 'fast_install', '빠른 설치', 'dormant');
insert into kb.playbook (tenant_id, id, name) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0007-000000000001', '시험 플레이북');
insert into kb.playbook_version (tenant_id, id, playbook_id, version, sections) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0007-000000000001', 1,
   '[{"key": "price_reply", "title": "가격 응대", "body": "", "concept_ids": []}, {"key": "next_step", "title": "다음 단계", "body": ""}]');
insert into platform.prompt_version (id, task_key, version, provider, model, system_prompt, content_hash) values
  ('f3000000-0000-0000-0009-000000000001', 'call.points', 100, 'fake', 'fake-model-1', '자리 표시', 'bp');
insert into ai.stage_run (tenant_id, id, call_id, stage, stage_version, input_hash, status) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0005-000000000001', 'f3000000-0000-0000-0003-000000000001',
   'points', 1, sha256('p1'), 'ok'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0005-000000000002', 'f3000000-0000-0000-0003-000000000001',
   'points', 1, sha256('p2'), 'ok');

-- ---------------------------------------------------------------------------
-- 1. 짚을 포인트의 정리
-- ---------------------------------------------------------------------------
set role t_api;
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', null, 'system');
insert into ai.next_point (tenant_id, id, lead_id, call_id, transcript_id, for_round, lane, stage_run_id, prompt_version_id,
                           model_version, playbook_version_id, obstacle, points, avoid) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0006-000000000001', 'f3000000-0000-0000-0002-000000000001',
   'f3000000-0000-0000-0003-000000000001', 'f3000000-0000-0000-0004-000000000001', 2, 'batch',
   'f3000000-0000-0000-0005-000000000001', 'f3000000-0000-0000-0009-000000000001', 'fake-model-1',
   'f3000000-0000-0000-0008-000000000001',
   '{"text": "  배우자 동의가 남은 것이 핵심 걸림돌이다. 이 줄은 여든 자를 넘기도록 일부러 아주 길게 늘여 쓴 줄이라서 저장할 때 잘려야 한다. 정말로 길다.", "evidence": [{"from_seq": 12, "to_seq": 12}]}',
   '[{"title": "배우자와 상의한 결과부터 묻기 — 이 제목은 마흔 자를 훌쩍 넘어가도록 일부러 길게 쓴 제목이다", "why": "지난 통화에서 배우자와 상의하겠다고 함",
      "opener": "지난번에 말씀하신 상의는 어떻게 되셨어요?", "track_key": "price_reply", "evidence": [{"from_seq": 12, "to_seq": 13}]},
     {"title": "근거 없는 포인트", "why": "", "opener": "안녕하세요", "evidence": [{"from_seq": 99, "to_seq": 99}]},
     {"title": "화법 없음", "why": "", "opener": "설치 일정은요?", "track_key": null, "evidence": [{"from_seq": 20, "to_seq": 20}]},
     {"title": "셋째", "why": "", "opener": "할부도 됩니다", "track_key": "no_such_item", "evidence": [{"from_seq": 21, "to_seq": 22}]},
     {"title": "넷째(넘침)", "why": "", "opener": "또", "evidence": [{"from_seq": 30, "to_seq": 30}]}]',
   '{"text": "할인 이야기를 먼저 꺼내지 않는다", "evidence": [{"from_seq": 77, "to_seq": 77}]}');
do $$
declare
  r ai.next_point := (select x from ai.next_point x where id = 'f3000000-0000-0000-0006-000000000001');
  p jsonb := r.points;
begin
  if jsonb_array_length(p) <> 3 then
    raise exception '포인트가 셋이 아님: %', p;
  end if;
  if char_length(p -> 0 ->> 'title') <> 40 or p -> 0 -> 'track' <> '{"key": "price_reply", "title": "가격 응대"}' then
    raise exception '제목 자르기나 화법 연결이 틀림: %', p -> 0;
  end if;
  if jsonb_typeof(p -> 1 -> 'track') <> 'null' or jsonb_typeof(p -> 2 -> 'track') <> 'null' then
    raise exception '없는 화법이 남음: %', p;
  end if;
  if char_length(r.obstacle ->> 'text') <> 80 or left(r.obstacle ->> 'text', 2) <> '배우' then
    raise exception '걸림돌 줄 다듬기가 틀림: %', r.obstacle;
  end if;
  if r.avoid is not null then
    raise exception '근거 없는 피할 것이 남음: %', r.avoid;
  end if;
  if r.drop_counts <> '{"no_evidence": 2, "unknown_track": 1, "over_limit": 1}' then
    raise exception '버린 수가 틀림: %', r.drop_counts;
  end if;
end $$;
-- 그림자 포인트(새 버전 비교용)
insert into ai.next_point (tenant_id, lead_id, call_id, transcript_id, for_round, mode, lane, stage_run_id, prompt_version_id,
                           model_version, points) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 'f3000000-0000-0000-0003-000000000001',
   'f3000000-0000-0000-0004-000000000001', 2, 'shadow', 'batch', 'f3000000-0000-0000-0005-000000000002',
   'f3000000-0000-0000-0009-000000000001', 'fake-model-1', '[]');
do $$
begin
  begin
    insert into ai.next_point (tenant_id, lead_id, call_id, transcript_id, for_round, lane, stage_run_id, prompt_version_id,
                               model_version, points) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 'f3000000-0000-0000-0003-000000000001',
       'f3000000-0000-0000-0004-000000000001', 2, 'batch', 'f3000000-0000-0000-0005-000000000002',
       'f3000000-0000-0000-0009-000000000001', 'fake-model-1', '[]');
    raise exception '같은 차수에 현재 포인트가 둘';
  exception when unique_violation then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  if (select count(*) from ai.next_point) <> 1 then
    raise exception '영업사원이 그림자 포인트를 보거나 자기 포인트를 못 봄';
  end if;
end $$;
commit;
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a2', 'rep');
do $$
begin
  if (select count(*) from ai.next_point) <> 0 then
    raise exception '다른 영업사원의 포인트가 보임';
  end if;
end $$;
commit;
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a3', 'leader');
do $$
begin
  if (select count(*) from ai.next_point) <> 2 then
    raise exception '리더가 그림자 포인트를 못 봄';
  end if;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 2. 확인 카드: 시스템이 만들고, 사람이 본인으로 답한다
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  begin
    insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, evidence) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000001', 'f3000000-0000-0000-0002-000000000001',
       1, 'decision', 'dnc_requested', '[{"from_seq": 3, "to_seq": 3}]');
    raise exception '영업사원이 확인 카드를 만듦';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;

begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', null, 'system');
insert into ai.confirmation_card (tenant_id, id, call_id, lead_id, rank, kind, item_key, probability, proposed, evidence) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0007-000000000001', 'f3000000-0000-0000-0003-000000000001',
   'f3000000-0000-0000-0002-000000000001', 1, 'decision', 'dnc_requested', 0.55, null, '[{"from_seq": 3, "to_seq": 3}]'),
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0007-000000000002', 'f3000000-0000-0000-0003-000000000001',
   'f3000000-0000-0000-0002-000000000001', 2, 'callback_time', 'callback', 0.7,
   '{"day": {"kind": "weekday", "weekday": 4, "week": "this"}, "part": "afternoon", "time": null, "approx": true}',
   '[{"from_seq": 30, "to_seq": 31}]');
do $$
begin
  begin
    insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, evidence) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000001', 'f3000000-0000-0000-0002-000000000001',
       3, 'number', 'budget', '[{"from_seq": 5, "to_seq": 5}]');
    raise exception '통화당 카드가 2장을 넘음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, evidence) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000002', 'f3000000-0000-0000-0002-000000000002',
       1, 'decision', 'wants_discount', '[{"from_seq": 5, "to_seq": 5}]');
    raise exception '정해지지 않은 결정 항목을 받음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, evidence) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0003-000000000002', 'f3000000-0000-0000-0002-000000000002',
       1, 'decision', 'declined', '[]');
    raise exception '근거 없는 카드를 받음';
  exception when check_violation then null;
  end;
  -- 시스템은 답할 수 없다(만료만 한다).
  begin
    update ai.confirmation_card set status = 'confirmed', answered_by = 'f3000000-0000-0000-0000-0000000000a1', answered_at = now()
    where id = 'f3000000-0000-0000-0007-000000000001';
    raise exception '시스템이 확인 카드에 답함';
  exception when insufficient_privilege then null;
  end;
end $$;
commit;

-- 다른 영업사원은 이 카드를 보지도 답하지도 못한다.
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a2', 'rep');
do $$
declare n int;
begin
  if (select count(*) from ai.confirmation_card) <> 0 then
    raise exception '다른 영업사원의 카드가 보임';
  end if;
  update ai.confirmation_card set status = 'rejected', answered_by = 'f3000000-0000-0000-0000-0000000000a2', answered_at = now()
  where id = 'f3000000-0000-0000-0007-000000000001';
  get diagnostics n = row_count;
  if n <> 0 then raise exception '다른 영업사원이 카드에 답함'; end if;
end $$;
commit;

begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a1', 'rep');
do $$
begin
  -- 남의 이름으로 답할 수 없다.
  begin
    update ai.confirmation_card set status = 'confirmed', answered_by = 'f3000000-0000-0000-0000-0000000000a3', answered_at = now()
    where id = 'f3000000-0000-0000-0007-000000000001';
    raise exception '남의 이름으로 답함';
  exception when insufficient_privilege then null;
  end;
  -- 답하면서 제안값을 바꿀 수 없다.
  begin
    update ai.confirmation_card set status = 'confirmed', answered_by = 'f3000000-0000-0000-0000-0000000000a1', answered_at = now(),
                                    proposed = '{"day": {"kind": "relative", "days": 1}, "part": "any", "time": null, "approx": false}'
    where id = 'f3000000-0000-0000-0007-000000000002';
    raise exception '답하면서 제안값을 바꿈';
  exception when check_violation then null;
  end;
  -- 답한 사람 없이 확정할 수 없다.
  begin
    update ai.confirmation_card set status = 'confirmed' where id = 'f3000000-0000-0000-0007-000000000001';
    raise exception '답한 사람 없이 확정됨';
  exception when insufficient_privilege or check_violation then null;
  end;
end $$;
update ai.confirmation_card set status = 'rejected', answered_by = 'f3000000-0000-0000-0000-0000000000a1', answered_at = now()
where id = 'f3000000-0000-0000-0007-000000000001';
do $$
begin
  begin
    update ai.confirmation_card set status = 'confirmed' where id = 'f3000000-0000-0000-0007-000000000001';
    raise exception '답한 카드의 답을 바꿈';
  exception when check_violation then null;
  end;
end $$;
commit;

-- ---------------------------------------------------------------------------
-- 3. 브리프: 칸마다 출처, 첫 통화와 다음 통화의 구분, 대조군에는 포인트가 없다
-- ---------------------------------------------------------------------------
begin;
select pg_temp.enter('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0000-0000000000a1', 'rep');
insert into ai.brief (tenant_id, id, lead_id, round_no, kind, template_version, content, input_hash, points_id) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0002-000000000001',
   2, 'followup', 1,
   '{"cells": [{"slot": "situation", "text": "배우자와 상의 중", "src": [{"type": "call_analysis", "id": "x"}]}], "points": []}',
   sha256('b1'), 'f3000000-0000-0000-0006-000000000001');
do $$
begin
  begin
    insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 3, 'followup', 1,
       '{"cells": [{"slot": "situation", "text": "출처 없는 문장"}]}', sha256('b2'));
    raise exception '출처 없는 칸을 받음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 3, 'followup', 1,
       '{"cells": [{"slot": "situation", "text": "빈 출처", "src": []}]}', sha256('b2'));
    raise exception '빈 출처 칸을 받음';
  exception when check_violation then null;
  end;
  begin
    insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 2, 'first', 1, '{"cells": []}', sha256('b3'));
    raise exception '2차에 첫 통화 브리프';
  exception when check_violation then null;
  end;
  begin
    insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash, points_id, control_arm) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000001', 3, 'followup', 1, '{"cells": []}', sha256('b4'),
       'f3000000-0000-0000-0006-000000000001', true);
    raise exception '대조군 브리프에 포인트';
  exception when check_violation then null;
  end;
  -- 다른 영업사원의 문의에는 브리프를 쓸 수 없다.
  begin
    insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0002-000000000002', 1, 'first', 1, '{"cells": []}', sha256('b5'));
    raise exception '남의 문의에 브리프를 씀';
  exception when insufficient_privilege then null;
  end;
end $$;

-- 도움 됨: 본인 것만, 정해진 자리만, 브리프와 같은 문의만
insert into ai.brief_feedback (tenant_id, brief_id, lead_id, membership_id, target, helpful) values
  ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0002-000000000001',
   'f3000000-0000-0000-0000-0000000000a1', 'point:1', true);
do $$
begin
  begin
    insert into ai.brief_feedback (tenant_id, brief_id, lead_id, membership_id, target, helpful) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0002-000000000001',
       'f3000000-0000-0000-0000-0000000000a2', 'point:2', true);
    raise exception '남의 이름으로 도움 됨을 남김';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into ai.brief_feedback (tenant_id, brief_id, lead_id, membership_id, target, helpful) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0002-000000000001',
       'f3000000-0000-0000-0000-0000000000a1', 'point:4', true);
    raise exception '없는 자리에 도움 됨';
  exception when check_violation then null;
  end;
end $$;
commit;
reset role;

do $$
begin
  begin
    insert into ai.brief_feedback (tenant_id, brief_id, lead_id, membership_id, target, helpful) values
      ('f3000000-0000-0000-0000-000000000001', 'f3000000-0000-0000-0008-000000000001', 'f3000000-0000-0000-0002-000000000002',
       'f3000000-0000-0000-0000-0000000000a1', 'point:2', true);
    raise exception '브리프와 다른 문의로 도움 됨을 남김';
  exception when foreign_key_violation then null;
  end;
end $$;
