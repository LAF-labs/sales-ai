-- 010_isolation.sql
-- 고객사 격리와 열람 범위 테스트. 실패하면 예외로 멈춘다.
-- 고객사 A(영업사원 2명, 리더 1명)와 고객사 B를 만들고, 서로의 데이터가 어떤 경로로도 보이지 않는지 확인한다.

\set ON_ERROR_STOP on
\ir lib/context.psql

-- 테스트용 로그인 역할(t_api, t_chat, t_console)은 lib/context.psql이 만든다.

-- ---------------------------------------------------------------------------
-- 0. 스키마 규칙 검사
-- ---------------------------------------------------------------------------
do $$
declare n int; msg text;
begin
  select count(*), string_agg(problem, E'\n') into n, msg from app.check_tenant_invariants();
  if n > 0 then raise exception E'스키마 규칙 위반 % 건:\n%', n, msg; end if;
end $$;

-- ---------------------------------------------------------------------------
-- 준비: 슈퍼유저로 두 고객사의 데이터를 넣는다(슈퍼유저는 RLS를 받지 않는다).
-- ---------------------------------------------------------------------------
insert into platform.tenant (id, slug, name, status) values
  ('a0000000-0000-0000-0000-000000000001', 'tenant-a', 'A사', 'active'),
  ('b0000000-0000-0000-0000-000000000001', 'tenant-b', 'B사', 'active');

insert into platform.user_account (id, auth_subject, display_name) values
  ('00000000-0000-0000-0000-0000000000a1', 'sub-a-rep1',   'A 영업1'),
  ('00000000-0000-0000-0000-0000000000a2', 'sub-a-rep2',   'A 영업2'),
  ('00000000-0000-0000-0000-0000000000a3', 'sub-a-leader', 'A 리더'),
  ('00000000-0000-0000-0000-0000000000b1', 'sub-b-rep1',   'B 영업1');

insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000a1', 'rep',    'A 영업1'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000a2', 'rep',    'A 영업2'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', '00000000-0000-0000-0000-0000000000a3', 'leader', 'A 리더'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000b1', '00000000-0000-0000-0000-0000000000b1', 'rep',    'B 영업1');

insert into core.product (tenant_id, id, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-00000000e001', '상품 A'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-00000000e001', '상품 B');

insert into core.lead_source (tenant_id, id, kind, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-00000000f001', 'meta_lead_ads', 'A 광고'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-00000000f001', 'meta_lead_ads', 'B 광고');

insert into core.follow_up_policy (tenant_id, id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000d1'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000d1');

insert into kb.concept (tenant_id, id, ctype, key, label) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000c1', 'objection', 'price_too_high', '가격 부담'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000c1', 'objection', 'price_too_high', '가격 부담');

insert into kb.playbook (tenant_id, id, name) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e1', 'A 기본'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000e1', 'B 기본');
insert into kb.playbook_version (tenant_id, id, playbook_id, version, sections, status, approved_by, approved_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e2', 'a0000000-0000-0000-0000-0000000000e1', 1, '[]', 'active', 'a0000000-0000-0000-0000-0000000000a3', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000e3', 'a0000000-0000-0000-0000-0000000000e1', 2, '[]', 'draft',  null, null),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000e2', 'b0000000-0000-0000-0000-0000000000e1', 1, '[]', 'draft',  null, null);

insert into kb.proposal (tenant_id, id, ptype, title, rationale, change, evidence) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f1', 'add_lesson', 'A 개선안', '근거', '{}', '{}'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000f1', 'add_lesson', 'B 개선안', '근거', '{}', '{}');

insert into kb.lesson (tenant_id, id, statement, status, approved_by, approved_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f2', 'A 승인 교훈', 'approved', 'a0000000-0000-0000-0000-0000000000a3', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000f3', 'A 가설 교훈', 'hypothesis', null, null),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-0000000000f2', 'B 승인 교훈', 'approved', 'b0000000-0000-0000-0000-0000000000b1', now());

insert into core.contact (tenant_id, id, name_enc, phone_enc, phone_bidx) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c01', '\x01', '\x01', '\x01'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c02', '\x02', '\x02', '\x02'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000c01', '\x03', '\x03', '\x03');

insert into core.lead (tenant_id, id, contact_id, source_id, product_id, status, assigned_membership_id, assigned_at) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000c01', 'a0000000-0000-0000-0000-00000000f001', 'a0000000-0000-0000-0000-00000000e001', 'assigned', 'a0000000-0000-0000-0000-0000000000a1', now()),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000c02', 'a0000000-0000-0000-0000-00000000f001', 'a0000000-0000-0000-0000-00000000e001', 'assigned', 'a0000000-0000-0000-0000-0000000000a2', now()),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000c01', 'b0000000-0000-0000-0000-00000000f001', 'b0000000-0000-0000-0000-00000000e001', 'assigned', 'b0000000-0000-0000-0000-0000000000b1', now());

insert into core.lead_assignment (tenant_id, lead_id, membership_id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000a1'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000a2'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000b1');

insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, round_no) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000a1', now(), true, 1),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000a2', now(), true, 1),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000b1', now(), true, 1);

insert into core.recording_upload (tenant_id, call_id, lead_id, object_key, delete_after) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a/1', now() + interval '1 day'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a/2', now() + interval '1 day'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b/1', now() + interval '1 day');

insert into core.transcript (tenant_id, id, call_id, lead_id, stt_provider, stt_model, redaction_version, body_enc) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000301', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', '\x01'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000302', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'x', 'x', 'r1', '\x02'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000301', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', '\x03');

insert into core.follow_up (tenant_id, lead_id, after_call_id, round_no) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000201', 2),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000202', 2),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000201', 2);

insert into core.rep_daily_stats (tenant_id, day, membership_id, call_attempts) values
  ('a0000000-0000-0000-0000-000000000001', current_date, 'a0000000-0000-0000-0000-0000000000a1', 5),
  ('a0000000-0000-0000-0000-000000000001', current_date, 'a0000000-0000-0000-0000-0000000000a2', 7),
  ('b0000000-0000-0000-0000-000000000001', current_date, 'b0000000-0000-0000-0000-0000000000b1', 9);

insert into core.audit_log (tenant_id, actor_kind, action) values
  ('a0000000-0000-0000-0000-000000000001', 'system', 'seed'),
  ('b0000000-0000-0000-0000-000000000001', 'system', 'seed');


insert into platform.ai_task (key, description, kind) values
  ('call.extract', '통화 분석', 'generate'), ('call.judge', '통화 판단', 'judge');
insert into platform.question_def (key, version, qtype, instructions, status) values
  ('call.outcome', 1, 'choice', 'What was the outcome of this sales call?', 'active');

insert into ai.run (tenant_id, task_key, provider, model, status) values
  ('a0000000-0000-0000-0000-000000000001', 'call.extract', 'anthropic', 'm', 'ok'),
  ('b0000000-0000-0000-0000-000000000001', 'call.extract', 'anthropic', 'm', 'ok');

insert into ai.call_analysis (tenant_id, call_id, lead_id, transcript_id, summary) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', 'A1 요약'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000302', 'A2 요약'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000301', 'B1 요약');

insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by) values
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"positive"', 'llm'),
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'call.outcome', 1, '"declined"', 'llm'),
  ('b0000000-0000-0000-0000-000000000001', 'call', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"positive"', 'llm');

insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000c1', 'a0000000-0000-0000-0000-000000000301', 'llm'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-0000000000c1', 'a0000000-0000-0000-0000-000000000302', 'llm'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-0000000000c1', 'b0000000-0000-0000-0000-000000000301', 'llm');

insert into platform.question_def (key, version, qtype, instructions, param_kind, status) values
  ('concept.objection', 1, 'noul', 'Did the customer express this concern: {description}?', 'concept', 'active');
insert into platform.question_set (id, key, version, model, status) values
  ('00000000-0000-0000-0000-00000000a5e1', 'call.judge', 1, 'judge-model-2026-01-01', 'draft');
insert into platform.question_set_member (set_id, question_key, question_version) values
  ('00000000-0000-0000-0000-00000000a5e1', 'call.outcome', 1),
  ('00000000-0000-0000-0000-00000000a5e1', 'concept.objection', 1);
update platform.question_set set status = 'active' where id = '00000000-0000-0000-0000-00000000a5e1';
insert into ai.judge_pass (tenant_id, id, call_id, lead_id, transcript_id, question_set_id, model_version, results) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000501', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', '00000000-0000-0000-0000-00000000a5e1', 'judge-model-2026-01-01',
   '{"call.outcome": {"answer": "positive", "p": 0.93}, "concept.objection": {"price_too_high": {"p": 0.97}, "no_time": {"p": 0.02}}}'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000501', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000301', '00000000-0000-0000-0000-00000000a5e1', 'judge-model-2026-01-01',
   '{"call.outcome": {"answer": "positive", "p": 0.91}, "concept.objection": {"price_too_high": {"p": 0.10}}}');

insert into ai.concept_mention (tenant_id, call_id, lead_id, transcript_id, ctype, phrase, evidence) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', 'objection', '배송 기간 걱정', '[{"from_seq": 1, "to_seq": 2}]'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000301', 'objection', '설치 일정', '[{"from_seq": 0, "to_seq": 0}]');

insert into ai.customer_card (tenant_id, contact_id, card, content_hash) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c01', '{"v": 1}', '\x01'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c02', '{"v": 1}', '\x02'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000c01', '{"v": 1}', '\x03');

insert into kb.relation_stat (tenant_id, as_of, window_days, metric, n_leads, n_eff, s_eff, rate_raw, prior_rate, prior_source, m, rate_shrunk, alpha, beta) values
  ('a0000000-0000-0000-0000-000000000001', current_date, 180, 'won', 2, 2, 0, 0, null, 'none', 0, 0, 0, 2),
  ('b0000000-0000-0000-0000-000000000001', current_date, 180, 'won', 1, 1, 1, 1, null, 'none', 0, 1, 1, 0);

insert into ai.brief (tenant_id, lead_id, round_no, kind, status, template_version, content, input_hash) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 1, 'first', 'ready', 1, '{"cells": []}', sha256('brief-a1')),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 1, 'first', 'ready', 1, '{"cells": []}', sha256('brief-a2')),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 1, 'first', 'ready', 1, '{"cells": []}', sha256('brief-b1'));

insert into platform.prompt_version (id, task_key, version, provider, model, system_prompt, content_hash) values
  ('00000000-0000-0000-0000-00000000f901', 'call.points', 1, 'fake', 'fake-model-1', '자리 표시', 'iso');
insert into ai.stage_run (tenant_id, id, call_id, stage, stage_version, input_hash, status) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000601', 'a0000000-0000-0000-0000-000000000201', 'points', 1, sha256('s1'), 'ok'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000602', 'a0000000-0000-0000-0000-000000000202', 'points', 1, sha256('s2'), 'ok'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000601', 'b0000000-0000-0000-0000-000000000201', 'points', 1, sha256('s3'), 'ok');
insert into ai.next_point (tenant_id, lead_id, call_id, transcript_id, for_round, lane, stage_run_id, prompt_version_id, model_version, points) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000201',
   'a0000000-0000-0000-0000-000000000301', 2, 'batch', 'a0000000-0000-0000-0000-000000000601', '00000000-0000-0000-0000-00000000f901', 'fake-model-1', '[]'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000102', 'a0000000-0000-0000-0000-000000000202',
   'a0000000-0000-0000-0000-000000000302', 2, 'batch', 'a0000000-0000-0000-0000-000000000602', '00000000-0000-0000-0000-00000000f901', 'fake-model-1', '[]'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000101', 'b0000000-0000-0000-0000-000000000201',
   'b0000000-0000-0000-0000-000000000301', 2, 'batch', 'b0000000-0000-0000-0000-000000000601', '00000000-0000-0000-0000-00000000f901', 'fake-model-1', '[]');
-- 그림자 분석(새 프롬프트를 나란히 돌린 결과). 영업사원에게는 보이지 않아야 한다.
insert into ai.call_analysis (tenant_id, call_id, lead_id, transcript_id, summary, mode, is_current) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', 'A1 그림자 요약', 'shadow', false);
-- 모델 배치 기록: 워커가 쓰고 리더 이상이 본다.
insert into ai.model_batch (tenant_id, task_key, provider, external_id, items) values
  ('a0000000-0000-0000-0000-000000000001', 'call.points', 'fake', 'batch_a1', '[{"call_id": "a0000000-0000-0000-0000-000000000201"}]'),
  ('b0000000-0000-0000-0000-000000000001', 'call.points', 'fake', 'batch_b1', '[{"call_id": "b0000000-0000-0000-0000-000000000201"}]');
-- 확인 카드는 시스템만 만든다(트리거). 슈퍼유저 세션에도 컨텍스트가 필요하다.
begin;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', null, 'system');
insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, probability, evidence) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101',
   1, 'decision', 'callback_requested', 0.6, '[{"from_seq": 0, "to_seq": 0}]'),
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000202', 'a0000000-0000-0000-0000-000000000102',
   1, 'decision', 'callback_requested', 0.6, '[{"from_seq": 0, "to_seq": 0}]');
commit;
begin;
select pg_temp.enter('b0000000-0000-0000-0000-000000000001', null, 'system');
insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, probability, evidence) values
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000201', 'b0000000-0000-0000-0000-000000000101',
   1, 'decision', 'callback_requested', 0.6, '[{"from_seq": 0, "to_seq": 0}]');
commit;
insert into ai.brief_feedback (tenant_id, brief_id, lead_id, membership_id, target, helpful)
select b.tenant_id, b.id, b.lead_id, l.assigned_membership_id, 'cell:situation', true
from ai.brief b join core.lead l on l.tenant_id = b.tenant_id and l.id = b.lead_id;

insert into ai.gold_label (tenant_id, question_key, subject_type, subject_id, label, source, split) values
  ('a0000000-0000-0000-0000-000000000001', 'call.outcome', 'call', 'a0000000-0000-0000-0000-000000000201', '"positive"', 'review', 'calibration'),
  ('b0000000-0000-0000-0000-000000000001', 'call.outcome', 'call', 'b0000000-0000-0000-0000-000000000201', '"positive"', 'review', 'calibration');

insert into ai.chat_session (tenant_id, id, membership_id) values
  ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000401', 'a0000000-0000-0000-0000-0000000000a3'),
  ('b0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000401', 'b0000000-0000-0000-0000-0000000000b1');

-- 검사 도우미: 모든 고객사 테이블에서 조건에 맞는 행 수의 합을 센다.
create or replace function pg_temp.count_where(cond text) returns bigint
language plpgsql as $$
declare t record; n bigint; total bigint := 0;
begin
  for t in
    select format('%I.%I', n.nspname, c.relname) as fq
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('core', 'ai', 'kb') and c.relkind in ('r', 'p') and not c.relispartition
  loop
    execute format('select count(*) from %s where %s', t.fq, cond) into n;
    total := total + n;
  end loop;
  return total;
end $$;
grant execute on function pg_temp.count_where(text) to public;

-- ---------------------------------------------------------------------------
-- 1. 컨텍스트가 없으면 아무것도 보이지 않는다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
do $$
begin
  if pg_temp.count_where('true') <> 0 then
    raise exception '컨텍스트 없이 행이 보임';
  end if;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 1-1. 서명된 컨텍스트: 위조, 변조, 재사용, 세션 잔류는 모두 0행이다.
-- ---------------------------------------------------------------------------
create temp table ctx_saved (token text);
grant select on ctx_saved to public;

-- 서명 없는 값, 형식만 맞춘 가짜 서명
begin;
set local role t_api;
set local app.ctx = 'v1.1.b0000000-0000-0000-0000-000000000001..admin.0000000000000000000000000000000000000000000000000000000000000000';
do $$
begin
  if pg_temp.count_where('true') <> 0 then raise exception '가짜 서명으로 행이 보임'; end if;
end $$;
-- 예전 방식의 값은 아무 효과가 없다.
set local app.tenant_id = 'b0000000-0000-0000-0000-000000000001';
set local app.role = 'admin';
do $$
begin
  if pg_temp.count_where('true') <> 0 then raise exception '서명 없는 예전 컨텍스트로 행이 보임'; end if;
end $$;
rollback;

-- 역할 칸만 바꾼 값(영업사원 서명에 admin을 적음)
begin;
set local role t_api;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a1', 'rep');
do $$
declare v text := current_setting('app.ctx');
begin
  if (select count(*) from core.lead) <> 1 then raise exception '정상 서명의 영업사원이 본인 문의를 못 봄'; end if;
  perform set_config('app.ctx', replace(v, '.rep.', '.admin.'), true);
  if pg_temp.count_where('true') <> 0 then raise exception '역할을 바꾼 서명으로 행이 보임'; end if;
  perform set_config('app.ctx', replace(v, 'a0000000-0000-0000-0000-0000000000a1', 'a0000000-0000-0000-0000-0000000000a2'), true);
  if pg_temp.count_where('true') <> 0 then raise exception '구성원을 바꾼 서명으로 행이 보임'; end if;
end $$;
rollback;

-- 다른 거래의 값을 다시 쓰기
begin;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', 'leader');
insert into ctx_saved select current_setting('app.ctx');
commit;
begin;
set local role t_api;
do $$
begin
  perform set_config('app.ctx', (select token from ctx_saved), true);
  if pg_temp.count_where('true') <> 0 then raise exception '지난 거래의 서명을 다시 써서 행이 보임'; end if;
end $$;
rollback;

-- 세션 단위로 잘못 넣은 값은 다음 거래에 새지 않는다(트랜잭션 모드 연결 풀의 실수).
begin;
select set_config('app.ctx', pg_temp.ctx_token('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', 'leader'), false);
commit;
begin;
set local role t_api;
do $$
begin
  if current_setting('app.ctx', true) is null then raise exception '시험 준비 실패: 세션 값이 없음'; end if;
  if pg_temp.count_where('true') <> 0 then raise exception '세션에 남은 서명이 다음 거래에서 통함'; end if;
end $$;
rollback;
reset app.ctx;

-- 폐기한 키와 없는 키
insert into app.context_key (id, secret) values (2, ext.gen_random_bytes(32));
begin;
set local role t_api;
do $$
begin
  perform set_config('app.ctx', pg_temp.ctx_token('a0000000-0000-0000-0000-000000000001', null, 'leader', 2), true);
  if (select count(*) from core.lead) <> 2 then raise exception '새 키로 서명한 값이 통하지 않음'; end if;
end $$;
rollback;
update app.context_key set retired_at = now() where id = 2;
begin;
set local role t_api;
do $$
begin
  perform set_config('app.ctx', pg_temp.ctx_token('a0000000-0000-0000-0000-000000000001', null, 'leader', 2), true);
  if pg_temp.count_where('true') <> 0 then raise exception '폐기한 키의 서명으로 행이 보임'; end if;
  perform set_config('app.ctx', replace(pg_temp.ctx_token('a0000000-0000-0000-0000-000000000001', null, 'leader'), 'v1.1.', 'v1.7.'), true);
  if pg_temp.count_where('true') <> 0 then raise exception '없는 키 번호로 행이 보임'; end if;
end $$;
rollback;

-- 응용 역할은 서명 키를 읽을 수 없다.
begin;
set local role t_api;
do $$
begin
  begin
    perform 1 from app.context_key;
    raise exception 'API 역할이 서명 키를 읽음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 2. A사 리더: A사 데이터는 보이고 B사 데이터는 어느 테이블에서도 보이지 않는다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', 'leader');
do $$
declare n bigint;
begin
  if pg_temp.count_where($c$tenant_id <> 'a0000000-0000-0000-0000-000000000001'$c$) <> 0 then
    raise exception 'A사 컨텍스트에서 다른 고객사의 행이 보임';
  end if;
  select count(*) into n from core.lead;
  if n <> 2 then raise exception 'A사 리더가 보는 문의 수가 2가 아님: %', n; end if;
  select count(*) into n from core.transcript;
  if n <> 2 then raise exception 'A사 리더가 보는 전사본 수가 2가 아님: %', n; end if;
  select count(*) into n from kb.proposal;
  if n <> 1 then raise exception 'A사 리더가 보는 개선안 수가 1이 아님: %', n; end if;
  select count(*) into n from ai.call_analysis where mode = 'shadow';
  if n <> 1 then raise exception 'A사 리더가 그림자 분석을 못 봄: %', n; end if;
  select count(*) into n from ai.model_batch;
  if n <> 1 then raise exception 'A사 리더가 보는 모델 배치 수가 1이 아님: %', n; end if;
  select count(*) into n from platform.tenant;
  if n <> 1 then raise exception 'API 역할이 다른 고객사의 정보를 봄: %', n; end if;
end $$;

-- 다른 고객사 이름으로 쓰기 시도
do $$
begin
  begin
    insert into core.product (tenant_id, name) values ('b0000000-0000-0000-0000-000000000001', '침입');
    raise exception 'A사 컨텍스트에서 B사 행을 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    update core.lead set tenant_id = 'b0000000-0000-0000-0000-000000000001'
    where id = 'a0000000-0000-0000-0000-000000000101';
    raise exception 'A사 행의 고객사를 바꿀 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from intake.batch;
    raise exception 'API 역할이 반입 구역을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.user_account;
    raise exception 'API 역할이 계정 목록을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.inbound_event;
    raise exception 'API 역할이 수신 원본을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    update core.audit_log set action = 'x';
    raise exception '감사 기록을 고칠 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into core.transcript (tenant_id, call_id, lead_id, stt_provider, stt_model, redaction_version, version, is_current, body_enc)
    values ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201',
            'a0000000-0000-0000-0000-000000000101', 'x', 'x', 'r1', 2, false, '\x00');
    raise exception '워커가 아닌 역할이 전사본을 쓸 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;

-- 사용량은 현재 고객사에만 더해진다.
select platform.record_usage('stt_seconds', 60, 0.01);
do $$
begin
  -- 리더는 수신 경로를 등록할 수 없다(설정 권한 아님).
  begin
    perform platform.register_source_route('meta_leadgen', 'page1:form1', 'a0000000-0000-0000-0000-00000000f001');
    raise exception '설정 권한 없이 수신 경로를 등록함';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 수신 경로: 다른 고객사가 쓰는 식별자는 가져올 수 없다.
begin;
set local role t_api;
select pg_temp.enter('b0000000-0000-0000-0000-000000000001', null, 'admin');
select platform.register_source_route('meta_leadgen', 'page9:form9', 'b0000000-0000-0000-0000-00000000f001');
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', null, 'admin');
do $$
begin
  begin
    perform platform.register_source_route('meta_leadgen', 'page9:form9', 'a0000000-0000-0000-0000-00000000f001');
    raise exception '다른 고객사의 수신 경로를 가져올 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 수신 경로: 다른 고객사의 유입 경로를 가리킬 수 없다.
begin;
set local role t_api;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', null, 'admin');
do $$
begin
  begin
    perform platform.register_source_route('meta_leadgen', 'page7:form7', 'b0000000-0000-0000-0000-00000000f001');
    raise exception '수신 경로가 다른 고객사의 유입 경로를 가리킴';
  exception when foreign_key_violation then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 3. 복합 외래키: RLS를 우회하는 역할이라도 다른 고객사의 행을 가리킬 수 없다.
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    insert into core.call (tenant_id, lead_id, membership_id, started_at)
    values ('a0000000-0000-0000-0000-000000000001',
            'b0000000-0000-0000-0000-000000000101',     -- B사의 문의
            'a0000000-0000-0000-0000-0000000000a1', now());
    raise exception '다른 고객사의 문의를 가리키는 통화를 넣을 수 있음';
  exception when foreign_key_violation then null;
  end;
  begin
    insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source)
    values ('a0000000-0000-0000-0000-000000000001',
            'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101',
            'b0000000-0000-0000-0000-0000000000c1',     -- B사의 개념
            'a0000000-0000-0000-0000-000000000301',
            'llm');
    raise exception '다른 고객사의 개념을 가리키는 관찰을 넣을 수 있음';
  exception when foreign_key_violation then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 4. A사 영업사원 1: 본인 담당 문의와 그에 딸린 기록만 본다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a1', 'rep');
do $$
declare n bigint; t text;
begin
  foreach t in array array[
    'core.lead', 'core.contact', 'core.call', 'core.recording_upload', 'core.transcript',
    'core.follow_up', 'core.lead_assignment', 'core.rep_daily_stats',
    'ai.call_analysis', 'ai.judgment', 'ai.observation', 'ai.brief', 'ai.customer_card',
    'ai.next_point', 'ai.confirmation_card', 'ai.brief_feedback']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 1 then raise exception '영업사원 1이 % 에서 보는 행 수가 1이 아님: %', t, n; end if;
  end loop;

  foreach t in array array['kb.proposal', 'kb.experiment', 'ai.run', 'ai.gold_label', 'ai.calibration',
                           'ai.judge_pass', 'ai.concept_mention', 'ai.chat_session', 'core.audit_log',
                           'ai.stage_run', 'ai.decision', 'ai.prompt_block', 'ai.model_batch']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 0 then raise exception '영업사원이 % 를 볼 수 있음: %', t, n; end if;
  end loop;

  select count(*) into n from kb.lesson;
  if n <> 1 then raise exception '영업사원이 승인되지 않은 교훈을 봄: %', n; end if;
  select count(*) into n from kb.playbook_version;
  if n <> 1 then raise exception '영업사원이 활성이 아닌 플레이북 버전을 봄: %', n; end if;
  select count(*) into n from core.membership;
  if n <> 3 then raise exception '영업사원이 같은 고객사 구성원 목록을 못 봄: %', n; end if;

  -- 남의 문의는 고칠 수 없다(보이지 않으므로 0행).
  update core.lead set priority_score = 0.9 where id = 'a0000000-0000-0000-0000-000000000102';
  get diagnostics n = row_count;
  if n <> 0 then raise exception '영업사원이 남의 문의를 고침'; end if;

  -- 본인 문의는 고칠 수 있다.
  update core.lead set next_action_at = now() where id = 'a0000000-0000-0000-0000-000000000101';
  get diagnostics n = row_count;
  if n <> 1 then raise exception '영업사원이 본인 문의를 고치지 못함'; end if;

  -- 담당자를 바꿀 수는 없다.
  begin
    update core.lead set assigned_membership_id = 'a0000000-0000-0000-0000-0000000000a2'
    where id = 'a0000000-0000-0000-0000-000000000101';
    raise exception '영업사원이 담당자를 바꿀 수 있음';
  exception when insufficient_privilege then null;
  end;

  -- 설정과 지식은 바꿀 수 없다.
  begin
    insert into core.product (tenant_id, name) values ('a0000000-0000-0000-0000-000000000001', '임의 상품');
    raise exception '영업사원이 상품을 추가할 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into kb.lesson (tenant_id, statement, status, approved_by, approved_at)
    values ('a0000000-0000-0000-0000-000000000001', '임의 교훈', 'approved', 'a0000000-0000-0000-0000-0000000000a1', now());
    raise exception '영업사원이 교훈을 승인 상태로 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;

  -- 카드 사실은 보이는 문의의 그 연락처에 대해서만 고친다.
  insert into ai.correction (tenant_id, target_type, target_id, lead_id, field, after, membership_id)
  values ('a0000000-0000-0000-0000-000000000001', 'card_fact', 'a0000000-0000-0000-0000-000000000c01',
          'a0000000-0000-0000-0000-000000000101', 'budget', '{"value": 300}', 'a0000000-0000-0000-0000-0000000000a1');
  begin
    insert into ai.correction (tenant_id, target_type, target_id, lead_id, field, after, membership_id)
    values ('a0000000-0000-0000-0000-000000000001', 'card_fact', 'a0000000-0000-0000-0000-000000000c02',
            'a0000000-0000-0000-0000-000000000101', 'budget', '{"value": 1}', 'a0000000-0000-0000-0000-0000000000a1');
    raise exception '영업사원이 남의 연락처 카드를 고칠 수 있음(연락처 불일치)';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into ai.correction (tenant_id, target_type, target_id, lead_id, field, after, membership_id)
    values ('a0000000-0000-0000-0000-000000000001', 'card_fact', 'a0000000-0000-0000-0000-000000000c02',
            'a0000000-0000-0000-0000-000000000102', 'budget', '{"value": 1}', 'a0000000-0000-0000-0000-0000000000a1');
    raise exception '영업사원이 남의 문의로 카드를 고칠 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into ai.customer_card (tenant_id, contact_id, card, content_hash)
    values ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000c01', '{}', '\x00')
    on conflict (tenant_id, contact_id) do update set card = excluded.card;
    raise exception '영업사원이 카드를 직접 쓸 수 있음';
  exception when insufficient_privilege then null;
  end;

  -- 본인 통화의 결과를 사람 판단으로 고치는 것은 된다.
  insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by, is_current)
  values ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201',
          'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"undecided"', 'human', false);
  -- AI 판단인 척 넣는 것은 안 된다.
  begin
    insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, answer, decided_by, is_current)
    values ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201',
            'a0000000-0000-0000-0000-000000000101', 'call.outcome', 1, '"purchased"', 'llm', false);
    raise exception '영업사원이 AI 판단을 직접 넣을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 5. 설정 전용 운영자: 설정은 보고 고객 대화는 보지 못한다.
-- ---------------------------------------------------------------------------
begin;
set local role t_api;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', null, 'operator_config');
do $$
declare n bigint; t text;
begin
  select count(*) into n from core.lead_source;
  if n <> 1 then raise exception '설정 운영자가 유입 경로를 못 봄'; end if;
  foreach t in array array['core.lead', 'core.contact', 'core.call', 'core.transcript',
                           'ai.call_analysis', 'ai.brief', 'ai.judgment', 'ai.next_point', 'ai.confirmation_card']
  loop
    execute format('select count(*) from %s', t) into n;
    if n <> 0 then raise exception '설정 운영자가 % 를 볼 수 있음: %', t, n; end if;
  end loop;
  insert into core.product (tenant_id, name) values ('a0000000-0000-0000-0000-000000000001', '운영자가 넣은 상품');
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 6. 관리자 채팅용 역할: 뷰만 읽고, 뷰를 거쳐도 현재 고객사만 나오며, 컨텍스트를 바꿀 수 없다.
-- ---------------------------------------------------------------------------
begin;
set local role t_chat;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', 'leader');
do $$
declare n bigint;
begin
  select count(*) into n from analytics.lead_facts;
  if n <> 2 then raise exception '분석 뷰의 문의 수가 2가 아님: %', n; end if;
  select count(*) into n from analytics.call_facts;
  if n <> 2 then raise exception '분석 뷰의 통화 수가 2가 아님: %', n; end if;
  select count(*) into n from analytics.rep_daily;
  if n <> 2 then raise exception '분석 뷰의 성과 행 수가 2가 아님: %', n; end if;

  begin
    perform set_config('app.ctx', 'x', true);
    raise exception '분석 역할이 set_config를 실행할 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from core.lead;
    raise exception '분석 역할이 기본 테이블을 직접 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform 1 from platform.tenant;
    raise exception '분석 역할이 고객사 목록을 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- 분석 역할이 SET 문장으로 다른 고객사를 적어도(재현한 우회 경로) 서명이 없어 아무것도 보이지 않는다.
begin;
set local role t_chat;
select pg_temp.enter('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-0000000000a3', 'leader');
set local app.ctx = 'v1.1.b0000000-0000-0000-0000-000000000001..leader.0000000000000000000000000000000000000000000000000000000000000000';
do $$
declare n bigint;
begin
  select count(*) into n from analytics.lead_facts;
  if n <> 0 then raise exception '분석 역할이 SET으로 다른 고객사의 행을 봄: %', n; end if;
end $$;
rollback;

-- 컨텍스트가 없는 분석 역할은 뷰에서도 아무것도 보지 못한다.
begin;
set local role t_chat;
do $$
declare n bigint;
begin
  select count(*) into n from analytics.lead_facts;
  if n <> 0 then raise exception '컨텍스트 없는 분석 역할이 행을 봄: %', n; end if;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 7. 운영 콘솔 역할: 고객사 목록은 보지만 업무 데이터에는 권한이 없다.
-- ---------------------------------------------------------------------------
begin;
set local role t_console;
do $$
declare n bigint;
begin
  select count(*) into n from platform.tenant;
  if n <> 2 then raise exception '운영 콘솔이 고객사 목록을 못 봄: %', n; end if;
  begin
    perform 1 from core.lead;
    raise exception '운영 콘솔이 업무 데이터를 읽을 수 있음';
  exception when insufficient_privilege then null;
  end;
end $$;
rollback;

-- ---------------------------------------------------------------------------
-- 8. 사람의 확인이 필요한 상태는 사람 없이 될 수 없다.
-- ---------------------------------------------------------------------------
do $$
begin
  begin
    update kb.proposal set status = 'approved' where id = 'a0000000-0000-0000-0000-0000000000f1';
    raise exception '검토자 없이 개선안이 승인됨';
  exception when check_violation then null;
  end;
  begin
    update core.follow_up set status = 'scheduled', scheduled_at = now()
    where lead_id = 'a0000000-0000-0000-0000-000000000101';
    raise exception '확정한 사람 없이 재통화 일정이 잡힘';
  exception when check_violation then null;
  end;
  begin
    update kb.playbook_version set status = 'active' where id = 'b0000000-0000-0000-0000-0000000000e2';
    raise exception '승인자 없이 플레이북 버전이 활성화됨';
  exception when check_violation then null;
  end;
end $$;

-- 틀 질문은 한 통화에 항목마다 판단을 하나씩 가진다. 같은 항목의 현재 판단은 하나뿐이다.
begin;
insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, param_key, answer, decided_by) values
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'price_too_high', 'true', 'llm'),
  ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'no_time', 'false', 'llm');
do $$
begin
  begin
    insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, param_key, answer, decided_by) values
      ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'price_too_high', 'false', 'llm');
    raise exception '같은 항목에 현재 판단이 둘 생김';
  exception when unique_violation then null;
  end;
  -- 통화의 Jev 1차 판단은 판단 문서(ai.judge_pass)에만 있다. 항목마다 행을 만들 수 없다.
  begin
    insert into ai.judgment (tenant_id, subject_type, subject_id, lead_id, question_key, question_version, param_key, answer, decided_by, is_current) values
      ('a0000000-0000-0000-0000-000000000001', 'call', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'concept.objection', 1, 'no_time', 'false', 'jev', false);
    raise exception '통화의 Jev 판단이 항목 행으로 들어감';
  exception when check_violation then null;
  end;
  -- 같은 전사본에 같은 판단 묶음은 한 번만 부른다.
  begin
    insert into ai.judge_pass (tenant_id, call_id, lead_id, transcript_id, question_set_id, model_version, results, is_current) values
      ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-000000000301', '00000000-0000-0000-0000-00000000a5e1', 'judge-model-2026-01-01', '{}', false);
    raise exception '같은 요청의 판단 문서가 둘 생김';
  exception when unique_violation then null;
  end;
  -- Jev가 낸 관찰은 근거 문서를 가리켜야 한다.
  begin
    insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, source, is_current) values
      ('a0000000-0000-0000-0000-000000000001', 'a0000000-0000-0000-0000-000000000201', 'a0000000-0000-0000-0000-000000000101', 'a0000000-0000-0000-0000-0000000000c1', 'a0000000-0000-0000-0000-000000000301', 'jev', false);
    raise exception '근거 문서 없는 Jev 관찰이 들어감';
  exception when check_violation then null;
  end;
end $$;
rollback;

-- 전사 본문은 있거나, 지운 시각이 있거나 둘 중 하나다.
do $$
begin
  begin
    update core.transcript set body_enc = null where id = 'a0000000-0000-0000-0000-000000000301';
    raise exception '지운 기록 없이 전사 본문이 비워짐';
  exception when check_violation then null;
  end;
  begin
    update core.transcript set body_purged_at = now() where id = 'a0000000-0000-0000-0000-000000000301';
    raise exception '본문이 남아 있는데 지웠다고 기록됨';
  exception when check_violation then null;
  end;
end $$;

-- ---------------------------------------------------------------------------
-- 9. 월별 분할 조각을 만들어도 규칙이 유지된다.
-- ---------------------------------------------------------------------------
set role app_owner;
-- 조각은 항상 미리 만든다(다음 달 것). 기본 조각에 그 달의 행이 이미 있으면 만들 수 없다.
call app.ensure_month_partition('ai.run', (current_date + interval '1 month')::date);
call app.ensure_month_partition('core.audit_log', (current_date + interval '1 month')::date);
reset role;
do $$
declare n int; msg text;
begin
  select count(*), string_agg(problem, E'\n') into n, msg from app.check_tenant_invariants();
  if n > 0 then raise exception E'분할 조각 생성 뒤 규칙 위반 % 건:\n%', n, msg; end if;
end $$;

-- 구성원 목록 동기화 확인
do $$
declare n int;
begin
  select count(*) into n from platform.user_tenant;
  if n <> 4 then raise exception 'user_tenant 동기화 실패: %', n; end if;
end $$;
