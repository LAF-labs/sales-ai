-- 070_intake.sql
-- 초기 데이터 반입 구역. 운영 파트너에게서 받은 기존 영업 데이터를 그대로 올려 두고,
-- 고객사별로 분류(라벨링)한 뒤에만 core 스키마로 옮긴다.
-- 이 구역은 API 역할(app_rw)과 분석 역할(app_analytics)이 접근할 수 없다. 반입 작업 전용이다.

set role app_owner;

create table intake.batch (
  id             uuid primary key default app.uuid_v7(),
  partner_id     uuid references platform.partner (id),
  description    text not null,
  file_manifest  jsonb not null default '[]',   -- 받은 파일 목록과 해시
  status         text not null default 'received' check (status in (
                   'received', 'profiled', 'labeling', 'mapped', 'loaded', 'purged')),
  received_at    timestamptz not null default now(),
  purged_at      timestamptz                    -- 적재가 끝나면 원본 행을 지운 시각
);

-- 원본 행. 원본 구조를 모르는 상태에서 받으므로 jsonb로 그대로 둔다.
create table intake.raw_row (
  batch_id      uuid not null references intake.batch (id) on delete cascade,
  source_table  text not null,
  row_no        bigint not null,
  payload       jsonb not null,
  tenant_id     uuid references platform.tenant (id),   -- 분류 결과. null이면 아직 미분류
  label_rule_id uuid,
  load_status   text not null default 'pending' check (load_status in (
                  'pending', 'loaded', 'skipped', 'rejected')),
  load_error    text,
  primary key (batch_id, source_table, row_no)
);
create index raw_row_unlabeled on intake.raw_row (batch_id, source_table) where tenant_id is null;

-- 분류 규칙: "이 열의 값이 이러하면 이 고객사"라는 규칙과 그 적용 결과.
create table intake.label_rule (
  id           uuid primary key default app.uuid_v7(),
  batch_id     uuid not null references intake.batch (id) on delete cascade,
  tenant_id    uuid not null references platform.tenant (id),
  rule         jsonb not null,            -- {source_table, field, op, value}
  matched_rows bigint,
  note         text,
  created_by   uuid references platform.user_account (id),
  created_at   timestamptz not null default now()
);
alter table intake.raw_row
  add foreign key (label_rule_id) references intake.label_rule (id);

-- 항목 대응: 원본의 어느 열이 우리 스키마의 어느 항목이 되는지.
create table intake.field_mapping (
  batch_id       uuid not null references intake.batch (id) on delete cascade,
  source_table   text not null,
  source_field   text not null,
  target_entity  text not null check (target_entity in (
                   'contact', 'lead', 'call', 'call_note', 'outcome', 'campaign', 'membership', 'custom_field', 'ignore')),
  target_field   text,
  transform      text,                    -- 날짜 형식, 전화번호 정규화, 값 대응표 등
  is_pii         boolean not null default false,
  primary key (batch_id, source_table, source_field)
);

reset role;
