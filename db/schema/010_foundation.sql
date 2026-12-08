-- 010_foundation.sql
-- 확장, 스키마, 역할, 요청 컨텍스트 함수, RLS 헬퍼.
-- PostgreSQL 16 이상에서 동작한다. 18 이상에서는 app.uuid_v7()을 내장 uuidv7()로 바꿔도 된다.

create extension if not exists pgcrypto;
create extension if not exists pg_trgm;

-- ---------------------------------------------------------------------------
-- 역할
--   app_owner     : 모든 객체의 소유자. 마이그레이션만 사용. BYPASSRLS 없음.
--   app_rw        : API와 워커가 쓰는 역할. 항상 RLS 적용.
--   app_analytics : 관리자 AI 채팅이 만든 SQL을 실행하는 역할. analytics 뷰 읽기 전용.
--   app_platform  : 운영 콘솔과 로그인 처리용. platform 스키마만 다루고 고객사 업무 데이터에는 권한이 없다.
--   app_maint     : 고객사를 가로지르는 유지보수 전용(BYPASSRLS). 사람이 승인한 작업에만 사용.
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
end $$;

create schema if not exists app       authorization app_owner;  -- 컨텍스트 함수와 헬퍼
create schema if not exists platform  authorization app_owner;  -- 고객사에 속하지 않는 데이터
create schema if not exists core      authorization app_owner;  -- 고객사 업무 데이터
create schema if not exists ai        authorization app_owner;  -- AI 실행, 판단, 라벨, 브리프
create schema if not exists kb        authorization app_owner;  -- 영업 지식(개념, 플레이북, 개선안)
create schema if not exists intake    authorization app_owner;  -- 초기 데이터 반입용 격리 구역
create schema if not exists analytics authorization app_owner;  -- 관리자 분석용 뷰

revoke all on schema public from public;

-- 관리자 채팅이 만든 SQL이 컨텍스트를 바꾸지 못하게 한다.
-- app_analytics는 set_config를 실행할 수 없고, 컨텍스트는 신뢰하는 코드가 SET LOCAL로만 넣는다.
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
-- 요청 컨텍스트. API와 워커는 트랜잭션마다 아래 값을 SET LOCAL로 넣는다.
--   app.tenant_id      : 고객사
--   app.membership_id  : 고객사 안에서의 사용자(없으면 시스템 작업)
--   app.role           : rep | leader | admin | system | operator_config | operator_full
-- 값이 없으면 NULL이 되어 어떤 행도 보이지 않는다(기본 거부).
-- ---------------------------------------------------------------------------
create or replace function app.tenant_id() returns uuid
language sql stable parallel safe as $$
  select nullif(current_setting('app.tenant_id', true), '')::uuid
$$;

create or replace function app.membership_id() returns uuid
language sql stable parallel safe as $$
  select nullif(current_setting('app.membership_id', true), '')::uuid
$$;

create or replace function app.role() returns text
language sql stable parallel safe as $$
  select nullif(current_setting('app.role', true), '')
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
