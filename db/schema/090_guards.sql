-- 090_guards.sql
-- 격리 규칙이 스키마 전체에서 지켜지는지 검사하는 함수. CI와 마이그레이션 뒤에 실행한다.
-- 문제가 없으면 아무 행도 돌려주지 않는다.

set role app_owner;

create or replace function app.check_tenant_invariants()
returns table (problem text)
language plpgsql as $$
declare
  t record;
  fk record;
begin
  for t in
    select c.oid, n.nspname, c.relname, c.relkind, c.relrowsecurity, c.relforcerowsecurity, c.relispartition
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('core', 'ai', 'kb') and c.relkind in ('r', 'p')
  loop
    -- 1. tenant_id 컬럼이 있고 NOT NULL인가
    if not exists (
      select 1 from pg_attribute a
      where a.attrelid = t.oid and a.attname = 'tenant_id' and a.attnotnull and not a.attisdropped
    ) then
      problem := format('%I.%I: tenant_id NOT NULL 컬럼이 없음', t.nspname, t.relname);
      return next;
      continue;
    end if;

    if t.relispartition then
      -- 분할 조각은 부모를 통해서만 접근한다. 직접 권한이 있으면 안 된다.
      if has_table_privilege('app_rw', t.oid, 'select') or has_table_privilege('app_analytics', t.oid, 'select') then
        problem := format('%I.%I: 분할 조각에 직접 권한이 있음', t.nspname, t.relname);
        return next;
      end if;
      continue;
    end if;

    -- 2. RLS가 켜져 있고 소유자에게도 강제되는가
    if not (t.relrowsecurity and t.relforcerowsecurity) then
      problem := format('%I.%I: RLS가 켜져 있지 않거나 FORCE가 아님', t.nspname, t.relname);
      return next;
    end if;

    -- 3. 정책이 있고, 모든 정책이 고객사 조건을 포함하는가
    if not exists (select 1 from pg_policy p where p.polrelid = t.oid) then
      problem := format('%I.%I: 정책이 없음', t.nspname, t.relname);
      return next;
    end if;
    if exists (
      select 1 from pg_policy p
      where p.polrelid = t.oid
        and coalesce(pg_get_expr(p.polqual, p.polrelid), pg_get_expr(p.polwithcheck, p.polrelid))
            not like '%app.tenant_id()%'
    ) or exists (
      select 1 from pg_policy p
      where p.polrelid = t.oid
        and p.polwithcheck is not null
        and pg_get_expr(p.polwithcheck, p.polrelid) not like '%app.tenant_id()%'
    ) then
      problem := format('%I.%I: 고객사 조건이 없는 정책이 있음', t.nspname, t.relname);
      return next;
    end if;

    -- 4. tenant_id를 포함하는 유일 키가 있는가(복합 외래키의 대상)
    if not exists (
      select 1 from pg_constraint k
      where k.conrelid = t.oid and k.contype in ('p', 'u')
        and (select a.attnum from pg_attribute a where a.attrelid = t.oid and a.attname = 'tenant_id') = any (k.conkey)
    ) then
      problem := format('%I.%I: tenant_id를 포함한 유일 키가 없음', t.nspname, t.relname);
      return next;
    end if;

    -- 5. 분석 역할은 기본 테이블을 직접 읽을 수 없어야 한다
    if has_table_privilege('app_analytics', t.oid, 'select') then
      problem := format('%I.%I: app_analytics가 기본 테이블을 직접 읽을 수 있음', t.nspname, t.relname);
      return next;
    end if;
  end loop;

  -- 6. 고객사 테이블끼리의 외래키는 양쪽 모두 tenant_id를 포함해야 한다
  for fk in
    select k.conname,
           sn.nspname as src_schema, sc.relname as src_table,
           tn.nspname as dst_schema, tc.relname as dst_table,
           (select a.attnum from pg_attribute a where a.attrelid = sc.oid and a.attname = 'tenant_id') as src_tenant_att,
           (select a.attnum from pg_attribute a where a.attrelid = tc.oid and a.attname = 'tenant_id') as dst_tenant_att,
           k.conkey, k.confkey
    from pg_constraint k
    join pg_class sc on sc.oid = k.conrelid
    join pg_namespace sn on sn.oid = sc.relnamespace
    join pg_class tc on tc.oid = k.confrelid
    join pg_namespace tn on tn.oid = tc.relnamespace
    where k.contype = 'f'
      and k.conparentid = 0
      and sn.nspname in ('core', 'ai', 'kb')
      and tn.nspname in ('core', 'ai', 'kb')
  loop
    if not (fk.src_tenant_att = any (fk.conkey) and fk.dst_tenant_att = any (fk.confkey)) then
      problem := format('%I.%I -> %I.%I (%s): 외래키에 tenant_id가 빠짐',
                        fk.src_schema, fk.src_table, fk.dst_schema, fk.dst_table, fk.conname);
      return next;
    end if;
  end loop;

  -- 7. 반입 구역은 API와 분석 역할에 닫혀 있어야 한다
  if has_schema_privilege('app_rw', 'intake', 'usage') or has_schema_privilege('app_analytics', 'intake', 'usage') then
    problem := 'intake 스키마가 app_rw 또는 app_analytics에 열려 있음';
    return next;
  end if;

  -- 8. 분석 역할은 컨텍스트를 바꿀 수 없어야 한다
  if has_function_privilege('app_analytics', 'pg_catalog.set_config(text, text, boolean)', 'execute') then
    problem := 'app_analytics가 set_config를 실행할 수 있음';
    return next;
  end if;

  -- 9. 소유자 권한으로 도는 함수(SECURITY DEFINER)는 분석 역할이 실행할 수 없어야 한다.
  --    예외는 app.tenant_id() 하나다. 서명을 검사해 고객사 id만 돌려주고, 모든 정책이 이 함수를 부르므로
  --    분석 역할도 실행 권한이 있어야 뷰를 읽을 수 있다.
  for t in
    select n.nspname, p.proname, p.oid
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where p.prosecdef and n.nspname in ('app', 'platform', 'core', 'ai', 'kb', 'intake', 'analytics')
      and p.oid <> 'app.tenant_id()'::regprocedure
  loop
    if has_function_privilege('app_analytics', t.oid, 'execute') then
      problem := format('%I.%I: app_analytics가 SECURITY DEFINER 함수를 실행할 수 있음', t.nspname, t.proname);
      return next;
    end if;
  end loop;

  -- 10. 비밀값(컨텍스트 서명 키, 결정 난수의 고객사 비밀값)은 어떤 응용 역할도 읽을 수 없어야 한다
  for t in
    select s.tbl, r.role
    from unnest(array['app.context_key', 'app.tenant_seed']) as s(tbl)
    cross join unnest(array['app_rw', 'app_analytics', 'app_platform', 'app_maint', 'app_dispatch', 'app_aggregate']) as r(role)
    where to_regclass(s.tbl) is not null
  loop
    if has_table_privilege(t.role, t.tbl, 'select') then
      problem := format('%s를 %s가 읽을 수 있음', t.tbl, t.role);
      return next;
    end if;
  end loop;

  -- 11. 확장 함수(ext 스키마)는 소유자만 쓴다. 응용 역할이 hmac 등을 직접 부를 이유가 없다
  if has_schema_privilege('app_rw', 'ext', 'usage') or has_schema_privilege('app_analytics', 'ext', 'usage') then
    problem := 'ext 스키마가 응용 역할에 열려 있음';
    return next;
  end if;

  -- 12. 집계 전용 역할(app_aggregate)은 집계 함수의 소유자일 뿐이다: 로그인 없음, 구성원 없음, 소유한 테이블 없음,
  --     소유한 함수는 platform.refresh_industry_priors 하나. 응용과 분석 역할은 그 함수를 부를 수 없다.
  if exists (select 1 from pg_roles where rolname = 'app_aggregate' and rolcanlogin)
     or exists (select 1 from pg_auth_members m join pg_roles r on r.oid = m.roleid where r.rolname = 'app_aggregate') then
    problem := 'app_aggregate에 로그인이나 구성원이 있음';
    return next;
  end if;
  if exists (select 1 from pg_class c join pg_roles r on r.oid = c.relowner where r.rolname = 'app_aggregate')
     or exists (select 1 from pg_proc p join pg_roles r on r.oid = p.proowner
                where r.rolname = 'app_aggregate' and p.oid <> to_regprocedure('platform.refresh_industry_priors(date)')) then
    problem := 'app_aggregate가 집계 함수 밖의 객체를 소유함';
    return next;
  end if;
  if to_regprocedure('platform.refresh_industry_priors(date)') is not null
     and (has_function_privilege('app_rw', 'platform.refresh_industry_priors(date)', 'execute')
          or has_function_privilege('app_analytics', 'platform.refresh_industry_priors(date)', 'execute')) then
    problem := '응용 또는 분석 역할이 업종 집계 함수를 부를 수 있음';
    return next;
  end if;
  -- 13. 업종 초기값 표에는 고객사를 가리키는 칸이 없다
  if exists (select 1 from pg_attribute a where a.attrelid = to_regclass('platform.industry_prior')
             and a.attname = 'tenant_id' and not a.attisdropped) then
    problem := 'platform.industry_prior에 tenant_id가 있음';
    return next;
  end if;
end $$;

-- 월별 분할 조각 만들기(감사 기록, 모델 호출 기록).
create or replace procedure app.ensure_month_partition(parent regclass, month date)
language plpgsql as $$
declare
  p_start date := date_trunc('month', month)::date;
  p_end   date := (date_trunc('month', month) + interval '1 month')::date;
  p_name  text;
  p_schema text;
  p_table  text;
begin
  select n.nspname, c.relname into p_schema, p_table
  from pg_class c join pg_namespace n on n.oid = c.relnamespace where c.oid = parent;
  p_name := format('%s_%s', p_table, to_char(p_start, 'YYYYMM'));
  execute format('create table if not exists %I.%I partition of %s for values from (%L) to (%L)',
                 p_schema, p_name, parent, p_start, p_end);
end $$;

reset role;
