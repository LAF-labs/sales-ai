-- 040_kb.sql
-- 영업 지식: 개념(가벼운 온톨로지), 개념 간 관계, 플레이북, 교훈, 개선안, 실험.
-- 모든 행은 한 고객사에 속한다. 고객사 사이에 지식을 옮기는 경로는 없다.
-- 여러 고객사에 공통으로 쓰는 기본 지식은 platform.industry_pack에서 복사해 온다.

set role app_owner;

-- 개념: 통화에서 관찰할 수 있는 것에 붙이는 이름. 라벨링의 대상이자 지식의 마디.
create table kb.concept (
  tenant_id    uuid not null references platform.tenant (id),
  id           uuid not null default app.uuid_v7(),
  ctype        text not null check (ctype in (
                 'objection',        -- 거절 또는 망설임 사유
                 'need',             -- 고객이 원하는 것
                 'buying_signal',    -- 구매 신호
                 'persona',          -- 고객 유형
                 'topic',            -- 대화 주제
                 'competitor',
                 'talk_track',       -- 응대 방식
                 'outcome_reason')), -- 구매 또는 포기 사유
  key          text not null check (key ~ '^[a-z][a-z0-9_]{0,60}$'),
  label        text not null,
  description  text not null default '',   -- 판단 질문의 기준 문구로 쓰인다
  parent_id    uuid,
  status       text not null default 'active' check (status in ('candidate', 'active', 'retired')),
  origin       text not null default 'pack' check (origin in ('pack', 'leader', 'ai_proposal')),
  created_at   timestamptz not null default now(),
  retired_at   timestamptz,
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, ctype, key),
  foreign key (tenant_id, parent_id) references kb.concept (tenant_id, id)
);

-- 개념 간 관계와 그 근거 통계. 통계는 코드(SQL)가 계산하고 모델은 계산하지 않는다.
create table kb.concept_relation (
  tenant_id        uuid not null references platform.tenant (id),
  id               uuid not null default app.uuid_v7(),
  from_concept_id  uuid not null,
  rel              text not null check (rel in (
                     'handled_by',    -- 거절 사유 -> 효과가 있었던 응대
                     'indicates',     -- 신호 -> 결과
                     'often_with',    -- 함께 자주 나타남
                     'raised_by')),   -- 거절 사유 -> 고객 유형
  to_concept_id    uuid not null,
  stats            jsonb not null default '{}',   -- n, 전환 수, 기준 대비 차이, 신뢰구간, 집계 기간
  status           text not null default 'observed' check (status in ('observed', 'approved', 'retired')),
  computed_at      timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, from_concept_id, rel, to_concept_id),
  foreign key (tenant_id, from_concept_id) references kb.concept (tenant_id, id),
  foreign key (tenant_id, to_concept_id)   references kb.concept (tenant_id, id)
);

create table kb.playbook (
  tenant_id   uuid not null references platform.tenant (id),
  id          uuid not null default app.uuid_v7(),
  name        text not null,
  product_id  uuid,          -- null이면 고객사 공통
  created_at  timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, product_id) references core.product (tenant_id, id)
);

-- 플레이북 버전. 한 번 만든 버전은 고치지 않는다. 브리프는 어떤 버전으로 만들었는지 기록한다.
create table kb.playbook_version (
  tenant_id       uuid not null references platform.tenant (id),
  id              uuid not null default app.uuid_v7(),
  playbook_id     uuid not null,
  version         int  not null,
  sections        jsonb not null,   -- [{key, title, body, concept_ids[]}]
  change_summary  text,
  proposal_id     uuid,             -- 이 버전을 만든 개선안(있으면)
  status          text not null default 'draft' check (status in ('draft', 'active', 'archived')),
  approved_by     uuid,
  approved_at     timestamptz,
  created_at      timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, playbook_id, version),
  foreign key (tenant_id, playbook_id) references kb.playbook (tenant_id, id),
  foreign key (tenant_id, approved_by) references core.membership (tenant_id, id),
  check (status <> 'active' or (approved_by is not null and approved_at is not null))
);
create unique index playbook_version_one_active
  on kb.playbook_version (tenant_id, playbook_id) where status = 'active';

-- 개선안: AI가 제안하고 리더가 승인해야 반영되는 변경.
create table kb.proposal (
  tenant_id        uuid not null references platform.tenant (id),
  id               uuid not null default app.uuid_v7(),
  ptype            text not null check (ptype in (
                     'add_lesson', 'retire_lesson', 'edit_playbook',
                     'add_concept', 'merge_concept', 'adjust_follow_up_policy')),
  title            text not null,
  rationale        text not null,
  change           jsonb not null,    -- 적용할 변경(대상, 이전 값, 이후 값)
  evidence         jsonb not null,    -- 통계(n, 효과, 신뢰구간, 기간)와 근거 통화 id 목록
  expected_effect  jsonb,
  gates            jsonb not null default '{}',   -- 자동 점검 결과(표본 수, 근거 일치, 개인정보 없음)
  status           text not null default 'proposed' check (status in (
                     'proposed', 'approved', 'rejected', 'applied', 'rolled_back', 'expired')),
  edited_by_reviewer boolean not null default false,
  run_id           uuid,              -- ai.run 참조(분할 테이블이라 외래키는 걸지 않는다)
  reviewed_by      uuid,
  reviewed_at      timestamptz,
  review_note      text,
  applied_at       timestamptz,
  rollback_of      uuid,
  created_at       timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, reviewed_by) references core.membership (tenant_id, id),
  foreign key (tenant_id, rollback_of) references kb.proposal (tenant_id, id),
  -- 사람의 검토 없이는 승인, 반영 상태가 될 수 없다.
  check (status not in ('approved', 'applied', 'rolled_back') or (reviewed_by is not null and reviewed_at is not null))
);
create index proposal_inbox on kb.proposal (tenant_id, created_at desc) where status = 'proposed';

alter table kb.playbook_version
  add foreign key (tenant_id, proposal_id) references kb.proposal (tenant_id, id);

-- 교훈: 브리프에 끼워 넣는 짧은 지식. 승인된 것만 영업사원에게 노출된다.
create table kb.lesson (
  tenant_id      uuid not null references platform.tenant (id),
  id             uuid not null default app.uuid_v7(),
  statement      text not null,
  applies_to     jsonb not null default '{}',   -- concept_ids, product_id, 통화 차수 등 적용 조건
  evidence       jsonb not null default '{}',
  status         text not null default 'hypothesis'
                 check (status in ('hypothesis', 'approved', 'validated', 'retired')),
  proposal_id    uuid,
  approved_by    uuid,
  approved_at    timestamptz,
  created_at     timestamptz not null default now(),
  retired_at     timestamptz,
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, proposal_id) references kb.proposal (tenant_id, id),
  foreign key (tenant_id, approved_by) references core.membership (tenant_id, id),
  check (status not in ('approved', 'validated') or approved_by is not null)
);
create index lesson_active on kb.lesson (tenant_id) where status in ('approved', 'validated');

-- 실험: 승인한 변경을 일부에만 먼저 적용해 효과를 확인한다.
create table kb.experiment (
  tenant_id       uuid not null references platform.tenant (id),
  id              uuid not null default app.uuid_v7(),
  proposal_id     uuid not null,
  unit            text not null check (unit in ('lead', 'rep')),
  design          jsonb not null,            -- 배분 비율, 대상 조건, 최소 표본, 최대 기간
  primary_metric  text not null,
  status          text not null default 'running' check (status in ('running', 'stopped', 'concluded')),
  result          jsonb,
  decision        text check (decision in ('keep', 'rollback', 'inconclusive')),
  started_at      timestamptz not null default now(),
  ended_at        timestamptz,
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, proposal_id) references kb.proposal (tenant_id, id)
);

create table kb.experiment_assignment (
  tenant_id      uuid not null references platform.tenant (id),
  experiment_id  uuid not null,
  unit_id        uuid not null,
  arm            text not null check (arm in ('control', 'treatment')),
  assigned_at    timestamptz not null default now(),
  primary key (tenant_id, experiment_id, unit_id),
  foreign key (tenant_id, experiment_id) references kb.experiment (tenant_id, id)
);

-- 권한
-- 개념, 관계, 플레이북: 전원이 읽고 리더 이상이 바꾼다.
call app.rls_tenant_write_guard('kb.concept',          'app.can_curate()');
call app.rls_tenant_write_guard('kb.concept_relation', 'app.can_curate()');
call app.rls_tenant_write_guard('kb.playbook',         'app.can_curate()');

-- 플레이북 버전: 영업사원은 활성 버전만 본다.
call app.rls('kb.playbook_version',
  '(select app.can_curate()) or status = ''active''',
  '(select app.can_curate())');

-- 교훈: 영업사원은 승인된 것만 본다.
call app.rls('kb.lesson',
  '(select app.can_curate()) or status in (''approved'', ''validated'')',
  '(select app.can_curate())');

-- 개선안과 실험: 리더 이상만 본다.
call app.rls_tenant_restricted('kb.proposal',              '(select app.can_curate())');
call app.rls_tenant_restricted('kb.experiment',            '(select app.can_curate())');
call app.rls_tenant_restricted('kb.experiment_assignment', '(select app.can_curate())');

reset role;
