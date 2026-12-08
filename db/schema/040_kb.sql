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
  -- active: 쓰인다. dormant: 8주 동안 관찰이 없다. 프롬프트의 개념 목록에서는 빼지 않고(빼면 앞부분이 바뀌어 캐시가 깨진다)
  -- 브리프, 짚을 포인트, 대시보드 축에서 코드가 무시한다. 다시 관찰되면 active로 돌아온다.
  status       text not null default 'active' check (status in ('candidate', 'active', 'dormant', 'retired')),
  status_changed_at timestamptz not null default now(),
  origin       text not null default 'pack' check (origin in ('pack', 'leader', 'ai_proposal')),
  -- 결과가 정해진 뒤에만 나오는 개념(예: 결제 안내). 성사와 함께 움직일 수밖에 없어 통계와 예측 입력에서 뺀다.
  leaks_outcome boolean not null default false,
  created_at   timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, ctype, key),
  foreign key (tenant_id, parent_id) references kb.concept (tenant_id, id)
);

-- 개념 간 관계: 리더가 확정한 관계만 둔다(예: 이 반론에는 이 화법). 숫자는 kb.relation_stat 한 곳에만 있다.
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
  status           text not null default 'approved' check (status in ('approved', 'retired')),
  approved_by      uuid,
  approved_at      timestamptz,
  created_at       timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, from_concept_id, rel, to_concept_id),
  foreign key (tenant_id, from_concept_id) references kb.concept (tenant_id, id),
  foreign key (tenant_id, to_concept_id)   references kb.concept (tenant_id, id),
  foreign key (tenant_id, approved_by)     references core.membership (tenant_id, id),
  check (status <> 'approved' or approved_at is not null)
);

-- 관계 통계: 맥락(개념)이 나온 문의의 성사율과, 그 맥락에서 화법을 쓴 문의의 성사율.
-- 야간 작업(kb.refresh_relation_stats, 100_ontology.sql)이 고객사 단위로 전부 다시 계산해 날짜별 묶음으로 쌓는다.
--   세는 단위는 문의다. won은 종결된 문의에서만, advanced는 다음 대화나 종결로 결과가 난 문의에서만 센다.
--   애매한 관찰은 버리지 않고 보정한 확률(ai.observation.confidence)을 가중치로 센다. 문의 하나의 가중치는
--   그 개념 관찰 중 가장 높은 확률이고, 맥락+화법은 두 가중치의 곱이다. 비율과 축소는 가중 합(n_eff, s_eff)으로 한다.
--   작은 표본은 바로 위 단계로 당긴다: 맥락+화법 -> 맥락 -> 고객사 -> 업종 초기값(docs/design/07-build-decisions.md 3장).
--   context_concept_id와 subject_concept_id가 모두 null이면 고객사 기준선, subject만 null이면 맥락 기준선이다.
create table kb.relation_stat (
  tenant_id           uuid not null references platform.tenant (id),
  id                  uuid not null default app.uuid_v7(),
  as_of               date not null,              -- 이 날 0시(고객사 시간대)까지의 자료로 계산했다
  window_days         int  not null check (window_days between 7 and 730),   -- 접수일이 [as_of - window_days, as_of)인 문의
  metric              text not null check (metric in ('won', 'advanced')),
  context_concept_id  uuid,
  subject_concept_id  uuid,
  n_leads             int  not null check (n_leads >= 0),                      -- 칸에 든 문의 수(가중치 없이)
  n_eff               double precision not null check (n_eff >= 0 and n_eff <= n_leads + 1e-9),   -- 가중 문의 수
  s_eff               double precision not null check (s_eff >= 0 and s_eff <= n_eff + 1e-9),     -- 가중 성공 수
  rate_raw            double precision check (rate_raw between 0 and 1),     -- s_eff / n_eff. n_eff = 0이면 null
  prior_rate          double precision check (prior_rate between 0 and 1),   -- 당긴 기준. 없으면 null(축소하지 않음)
  prior_source        text not null check (prior_source in ('context', 'tenant', 'industry', 'pack', 'none')),
  m                   double precision not null check (m >= 0),
  rate_shrunk         double precision not null check (rate_shrunk between 0 and 1),
  alpha               double precision not null check (alpha >= 0),  -- 베타 분포: s_eff + m * prior_rate
  beta                double precision not null check (beta >= 0),   --            (n_eff - s_eff) + m * (1 - prior_rate)
  computed_at         timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  foreign key (tenant_id, context_concept_id) references kb.concept (tenant_id, id),
  foreign key (tenant_id, subject_concept_id) references kb.concept (tenant_id, id),
  check (subject_concept_id is null or context_concept_id is not null),
  check ((prior_source = 'none') = (prior_rate is null)),
  check (prior_source <> 'none' or m = 0)
);
create unique index relation_stat_key on kb.relation_stat (
  tenant_id, as_of, metric,
  coalesce(context_concept_id, '00000000-0000-0000-0000-000000000000'::uuid),
  coalesce(subject_concept_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index relation_stat_by_context on kb.relation_stat (tenant_id, context_concept_id, metric, as_of desc);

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

-- 관계 통계: 전원이 읽고(브리프의 근거), 야간 작업만 쓴다.
call app.rls_tenant_write_guard('kb.relation_stat',    'app.is_system()');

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
