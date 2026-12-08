-- 010_foundation.sql
-- 확장, 스키마, 역할, 요청 컨텍스트 함수, RLS 헬퍼.
-- PostgreSQL 16 이상에서 동작한다. 18 이상에서는 app.uuid_v7()을 내장 uuidv7()로 바꿔도 된다.

-- 확장은 전용 스키마에 둔다. 응용 역할은 이 스키마를 쓰지 않고, 소유자 권한 함수만 쓴다.
create schema if not exists ext;
create extension if not exists pgcrypto with schema ext;
create extension if not exists pg_trgm with schema ext;

-- ---------------------------------------------------------------------------
-- 역할
--   app_owner     : 모든 객체의 소유자. 마이그레이션만 사용. BYPASSRLS 없음.
--   app_rw        : API와 워커가 쓰는 역할. 항상 RLS 적용.
--   app_analytics : 관리자 AI 채팅이 만든 SQL을 실행하는 역할. analytics 뷰 읽기 전용.
--   app_platform  : 운영 콘솔과 로그인 처리용. platform 스키마만 다루고 고객사 업무 데이터에는 권한이 없다.
--   app_maint     : 고객사를 가로지르는 유지보수 전용(BYPASSRLS). 사람이 승인한 작업에만 사용.
--   app_dispatch  : 워커의 디스패처. 작업 큐(platform.job)의 함수만 실행한다. 테이블 권한이 없고 고객사 데이터를 보지 않는다.
--   app_aggregate : 업종 집계 초기값 함수의 소유자(BYPASSRLS). 로그인하지 않고 그 함수 하나에만 쓴다(ADR 0006).
-- 로그인 계정은 인프라에서 만들고 위 역할을 부여한다.
-- ---------------------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'app_owner') then
    create role app_owner nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_rw') then
    create role app_rw nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_analytics') then
    create role app_analytics nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_platform') then
    create role app_platform nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_maint') then
    create role app_maint nologin bypassrls;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_dispatch') then
    create role app_dispatch nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_aggregate') then
    create role app_aggregate nologin bypassrls;
  end if;
end $$;

create schema if not exists app       authorization app_owner;  -- 컨텍스트 함수와 헬퍼
create schema if not exists platform  authorization app_owner;  -- 고객사에 속하지 않는 데이터
create schema if not exists core      authorization app_owner;  -- 고객사 업무 데이터
create schema if not exists ai        authorization app_owner;  -- AI 실행, 판단, 라벨, 브리프
create schema if not exists kb        authorization app_owner;  -- 영업 지식(개념, 플레이북, 개선안)
create schema if not exists intake    authorization app_owner;  -- 초기 데이터 반입용 격리 구역
create schema if not exists analytics authorization app_owner;  -- 관리자 분석용 뷰

revoke all on schema public from public;
revoke all on schema ext from public;
grant usage on schema ext to app_owner;   -- 서명 검사(app.tenant_id)가 소유자 권한으로 hmac을 쓴다

-- 겹쳐 막기: 분석 역할은 set_config도 실행하지 못하게 한다. 컨텍스트 위조는 서명(app.ctx)이 막고,
-- 이 회수는 관리형 DB에서 허용되지 않을 수 있으므로 격리가 여기에 기대지 않는다.
revoke execute on function pg_catalog.set_config(text, text, boolean) from public;
grant  execute on function pg_catalog.set_config(text, text, boolean) to app_owner, app_rw, app_platform, app_maint;

set role app_owner;

-- ---------------------------------------------------------------------------
-- 시간순 UUID (v7). 인덱스 지역성이 좋아 대량 적재 테이블에 유리하다.
-- ---------------------------------------------------------------------------
create or replace function app.uuid_v7() returns uuid
language sql volatile parallel safe as $$
  select encode(
    set_bit(
      set_bit(
        overlay(uuid_send(gen_random_uuid())
                placing substring(int8send(floor(extract(epoch from clock_timestamp()) * 1000)::bigint) from 3)
                from 1 for 6),
        52, 1),
      53, 1),
    'hex')::uuid
$$;

-- ---------------------------------------------------------------------------
-- 요청 컨텍스트: 서명된 거래 단위 값 하나(app.ctx).
--
--   형식   v1.<키 번호>.<고객사 uuid>.<구성원 uuid 또는 빈 값>.<역할>.<HMAC-SHA256 hex>
--   서명   HMAC(키, 'v1|<키 번호>|<고객사>|<구성원>|<역할>|<pg_backend_pid()>|<거래 시작 시각, epoch 마이크로초>')
--   역할   rep | leader | admin | system | operator_config | operator_full
--
-- 응용 서버는 거래를 연 뒤 app.ctx_binding()으로 pid와 거래 시각을 받아 서명하고
-- SET LOCAL app.ctx = '<값>' 으로 넣는다(packages/db). 서명이 맞지 않으면 app.tenant_id()가 NULL이고,
-- 모든 고객사 정책이 tenant_id = app.tenant_id()를 AND로 갖고 있으므로 어떤 행도 보이지 않는다.
--   - 분석 역할이 SET으로 다른 고객사를 적어도 서명이 없다.
--   - 다른 연결이나 다른 거래의 값을 가져와도 pid와 거래 시각이 다르다.
--   - 세션 단위로 잘못 넣은 값은 다음 거래에서 시각이 달라 무효다(트랜잭션 모드 연결 풀에서 새지 않는다).
-- 근거: docs/adr/0007-signed-context-and-query-gate.md
-- ---------------------------------------------------------------------------

-- 서명 키. 소유자만 읽는다(어떤 응용 역할에도 권한을 주지 않는다).
-- 운영에서는 비밀 저장소의 값을 넣는다. 키 번호를 새로 넣고 옛 번호에 retired_at을 적어 교체한다.
create table app.context_key (
  id          smallint primary key check (id between 1 and 9999),
  secret      bytea not null check (octet_length(secret) >= 32),
  created_at  timestamptz not null default now(),
  retired_at  timestamptz
);

-- 서명 대상인 연결 식별자와 거래 시각. 응용 서버가 서명할 때 쓴다.
create or replace function app.ctx_binding(out pid int, out xact_us bigint)
language sql stable parallel safe as $$
  select pg_backend_pid(), (extract(epoch from transaction_timestamp()) * 1000000)::bigint
$$;

-- 값의 형식. 칸은 버전, 키 번호, 고객사, 구성원(빈 값 가능), 역할, 서명.
create or replace function app.ctx_format() returns text
language sql immutable parallel safe as $$
  select '^v1\.[0-9]{1,4}\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})?\.(rep|leader|admin|system|operator_config|operator_full)\.[0-9a-f]{64}$'
$$;

-- 형식이 맞을 때만 칸을 돌려준다. 서명 검사는 하지 않는다(app.tenant_id()가 한다).
create or replace function app.ctx_part(i int) returns text
language sql stable parallel safe as $$
  select (string_to_array(v, '.'))[i]
  from (select current_setting('app.ctx', true) as v) s
  where v ~ app.ctx_format()
$$;

-- 고객사. 서명이 이 연결과 이 거래에 맞을 때만 값을 돌려준다.
-- 모든 정책의 기준이므로 여기서만 서명을 검사한다. 정책 하나에 한 번 계산된다(InitPlan, 약 7µs).
create or replace function app.tenant_id() returns uuid
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_raw    text := current_setting('app.ctx', true);
  v_part   text[];
  v_secret bytea;
begin
  if v_raw is null or v_raw !~ app.ctx_format() then
    return null;
  end if;
  v_part := string_to_array(v_raw, '.');
  select k.secret into v_secret from app.context_key k where k.id = v_part[2]::smallint and k.retired_at is null;
  if v_secret is null then
    return null;
  end if;
  if encode(ext.hmac(convert_to(concat_ws('|', v_part[1], v_part[2], v_part[3], v_part[4], v_part[5],
                                          pg_backend_pid()::text,
                                          ((extract(epoch from transaction_timestamp()) * 1000000)::bigint)::text), 'UTF8'),
                     v_secret, 'sha256'), 'hex') <> v_part[6] then
    return null;
  end if;
  return v_part[3]::uuid;
end $$;

-- 구성원과 역할. 서명이 틀리면 app.tenant_id()가 NULL이 되어 이 값들은 쓰일 곳이 없다.
create or replace function app.membership_id() returns uuid
language sql stable parallel safe as $$
  select nullif(app.ctx_part(4), '')::uuid
$$;

create or replace function app.role() returns text
language sql stable parallel safe as $$
  select app.ctx_part(5)
$$;

-- 고객 대화 내용까지 볼 수 있는 역할인가(영업사원은 별도 규칙으로 본인 담당만).
create or replace function app.sees_all_content() returns boolean
language sql stable parallel safe as $$
  select coalesce(app.role() in ('leader', 'admin', 'system', 'operator_full'), false)
$$;

-- 사용자 없이 도는 시스템 작업인가(워커, 수신 처리, 배정).
create or replace function app.is_system() returns boolean
language sql stable parallel safe as $$
  select coalesce(app.role() = 'system', false)
$$;

-- 설정을 바꿀 수 있는 역할인가.
create or replace function app.can_configure() returns boolean
language sql stable parallel safe as $$
  select coalesce(app.role() in ('admin', 'system', 'operator_config', 'operator_full'), false)
$$;

-- 영업 지식과 개선안을 승인, 수정할 수 있는 역할인가.
create or replace function app.can_curate() returns boolean
language sql stable parallel safe as $$
  select coalesce(app.role() in ('leader', 'admin', 'system'), false)
$$;

-- ---------------------------------------------------------------------------
-- RLS 헬퍼. 고객사 테이블은 모두 app.rls 또는 그 래퍼를 거친다.
--   같은 고객사라는 조건은 항상 붙고, 그 위에 읽기 조건과 쓰기 조건을 따로 준다.
--   조건 문자열 안에서 바깥 테이블의 컬럼을 하위 질의에 쓸 때는 {t}.컬럼 으로 적는다.
-- ---------------------------------------------------------------------------
create or replace procedure app.rls(tbl regclass, read_cond text, write_cond text)
language plpgsql as $$
declare
  r text := replace(read_cond,  '{t}', tbl::text);
  w text := replace(write_cond, '{t}', tbl::text);
begin
  execute format('alter table %s enable row level security', tbl);
  execute format('alter table %s force row level security', tbl);
  execute format(
    'create policy tenant_select on %s for select
       using (tenant_id = (select app.tenant_id()) and (%s))', tbl, r);
  execute format(
    'create policy tenant_insert on %s for insert
       with check (tenant_id = (select app.tenant_id()) and (%s))', tbl, w);
  execute format(
    'create policy tenant_update on %s for update
       using (tenant_id = (select app.tenant_id()) and (%s) and (%s))
       with check (tenant_id = (select app.tenant_id()) and (%s))', tbl, r, w, w);
  execute format(
    'create policy tenant_delete on %s for delete
       using (tenant_id = (select app.tenant_id()) and (%s) and (%s))', tbl, r, w);
  execute format('grant select, insert, update, delete on %s to app_rw', tbl);
end $$;

-- 같은 고객사면 읽고 쓸 수 있다.
create or replace procedure app.rls_tenant(tbl regclass)
language plpgsql as $$
begin
  call app.rls(tbl, 'true', 'true');
end $$;

-- 읽기는 고객사 전원, 쓰기는 조건을 만족할 때만.
create or replace procedure app.rls_tenant_write_guard(tbl regclass, write_cond text)
language plpgsql as $$
begin
  call app.rls(tbl, 'true', format('(select %s)', write_cond));
end $$;

-- 읽기와 쓰기 모두 같은 조건을 만족할 때만.
create or replace procedure app.rls_tenant_restricted(tbl regclass, cond text)
language plpgsql as $$
begin
  call app.rls(tbl, cond, cond);
end $$;

-- 문의에 딸린 테이블. 보이는 문의(core.lead의 정책을 통과한 문의)에 속한 행만 읽는다.
-- 쓰기 조건 안에서 {visible}은 "보이는 문의에 속한다", {t}는 대상 테이블을 뜻한다.
-- 문의 열람 규칙은 core.lead의 정책 한 곳에만 있고, 딸린 테이블은 이 절차로 따라간다.
create or replace procedure app.rls_by_lead(tbl regclass, write_cond text, lead_col text default 'lead_id')
language plpgsql as $$
declare
  v text := format('exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.%I)', lead_col);
begin
  call app.rls(tbl,
    '(select app.sees_all_content()) or ' || v,
    replace(write_cond, '{visible}', v));
end $$;

-- 연락처에 딸린 테이블. 보이는 문의 가운데 이 연락처의 문의가 하나라도 있으면 읽는다.
create or replace procedure app.rls_by_contact(tbl regclass, write_cond text, contact_col text default 'contact_id')
language plpgsql as $$
declare
  v text := format('exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.contact_id = {t}.%I)', contact_col);
begin
  call app.rls(tbl,
    '(select app.sees_all_content()) or ' || v,
    replace(write_cond, '{visible}', v));
end $$;

-- updated_at 자동 갱신
create or replace function app.touch_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

reset role;

grant usage on schema app, platform, core, ai, kb to app_rw;
grant usage on schema app, analytics to app_analytics;
grant usage on schema app, platform to app_platform;
grant usage on schema app, platform, core, ai, kb, intake, analytics to app_maint;
grant execute on all functions in schema app to app_rw, app_analytics, app_platform, app_maint;
