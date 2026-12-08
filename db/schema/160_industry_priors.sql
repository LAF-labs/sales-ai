-- 160_industry_priors.sql
-- 업종 집계 초기값(ADR 0006). 고객사 사이에 건너는 것은 업종 단위의 집계 숫자뿐이다.
--   - 집계는 함수 하나(platform.refresh_industry_priors)가 한다. 이 함수만 고객사를 가로질러 읽는다.
--     소유자는 RLS를 우회하는 집계 전용 역할(app_aggregate)이고, 이 역할은 다른 일에 쓰지 않는다(로그인도, 구성원도 없다).
--   - 같은 업종의 기여 고객사가 5곳 미만인 숫자는 쓰지 않는다. 한 고객사의 비중은 20%를 넘지 않는다.
--   - 매월 1일 기준으로만 계산한다. 참여 고객사가 바뀌는 날 앞뒤 차이로 한 곳의 숫자가 드러나지 않게 하려는 것이다.
--   - 기여를 끈 고객사(settings.share_industry_stats = false)는 빼되, 초기값은 받는다(kb.tenant_prior).
-- 근거: docs/adr/0006-industry-aggregate-priors.md, docs/design/08-pipeline-and-loop-decisions.md 7장

set role app_owner;

-- 비중 상한이 있는 가중 평균. 상한을 넘는 곳은 상한으로 자르고, 남은 몫을 나머지에 원래 비율대로 다시 나눈다(넘는 곳이 없을 때까지).
-- 상한 × 곳 수가 1보다 작으면(상한을 지킬 수 없으면) null.
create or replace function platform.capped_mean(p_rates double precision[], p_weights double precision[], p_cap double precision)
returns double precision
language plpgsql immutable as $$
declare
  n        int := coalesce(cardinality(p_rates), 0);
  capped   boolean[];
  n_capped int := 0;
  free_sum double precision;
  free_mass double precision;
  changed  boolean;
  r        double precision := 0;
begin
  if n = 0 or n <> coalesce(cardinality(p_weights), 0) or p_cap * n < 1 - 1e-9
     or exists (select 1 from unnest(p_weights) w where w is null or w <= 0) then
    return null;
  end if;
  capped := array_fill(false, array[n]);
  loop
    free_mass := 1 - p_cap * n_capped;
    select coalesce(sum(p_weights[i]), 0) into free_sum from generate_subscripts(p_weights, 1) i where not capped[i];
    changed := false;
    for i in 1 .. n loop
      if not capped[i] and free_sum > 0 and p_weights[i] / free_sum * free_mass > p_cap + 1e-12 then
        capped[i] := true;
        n_capped := n_capped + 1;
        changed := true;
      end if;
    end loop;
    exit when not changed;
  end loop;
  free_mass := 1 - p_cap * n_capped;
  select coalesce(sum(p_weights[i]), 0) into free_sum from generate_subscripts(p_weights, 1) i where not capped[i];
  for i in 1 .. n loop
    r := r + p_rates[i] * case when capped[i] then p_cap else p_weights[i] / free_sum * free_mass end;
  end loop;
  return r;
end $$;

-- 업종 집계 초기값을 as_of(매월 1일) 기준으로 계산한다. 이미 그달 값이 있으면 아무것도 하지 않는다(같은 달은 고정).
-- 고객사마다 자기 시간대의 as_of 0시를 기준으로 한다.
--   connect       최근 90일 발신 통화의 연결률. 전체와 요일×시간대 칸. 한 고객사가 그 칸에서 20통 이상일 때 기여한다.
--   won           최근 180일 접수, 종결된 문의의 성사율. 전체와 유입 경로 유형별. 한 고객사가 20건 이상일 때 기여한다.
--   concept_seen  대화가 성립한 문의 가운데 업종 팩 표준 개념이 나온 비율(관찰 확률 가중). 대화 문의 20건 이상일 때.
--   concept_won   그 개념이 나온 종결 문의의 성사율(가중). 가중 표본 20 이상일 때.
-- 결과 뒤에만 나오는 개념(leaks_outcome)과 고객사가 만든 개념(origin <> pack)은 넣지 않는다.
create or replace function platform.refresh_industry_priors(p_as_of date)
returns int
language plpgsql security definer set search_path = pg_catalog, platform, core, ai, kb as $$
declare
  v_rows int;
begin
  if p_as_of is null or extract(day from p_as_of) <> 1 then
    raise exception 'industry priors are computed for the first day of a month only' using errcode = 'check_violation';
  end if;
  if exists (select 1 from platform.industry_prior where as_of = p_as_of) then
    return 0;
  end if;

  insert into platform.industry_prior (industry_pack_key, metric, dim, as_of, rate, n_tenants)
  with
  tenants as (
    select t.id, t.industry_pack_key as pack, t.timezone as tz, (p_as_of::timestamp at time zone t.timezone) as hi
    from platform.tenant t
    where t.status = 'active' and t.industry_pack_key is not null
      and coalesce(t.settings ->> 'share_industry_stats', 'true') <> 'false'
  ),
  calls as (
    select t.id as tenant_id, t.pack, core.time_cell(c.started_at, t.tz) as cell, coalesce(c.connected, false) as connected
    from tenants t
    join core.call c on c.tenant_id = t.id
    where c.direction = 'outbound' and c.started_at >= t.hi - interval '90 days' and c.started_at < t.hi
  ),
  leads as (
    select t.id as tenant_id, t.pack, l.id as lead_id, l.status, l.round_count, s.kind
    from tenants t
    join core.lead l on l.tenant_id = t.id
    left join core.lead_source s on s.tenant_id = l.tenant_id and s.id = l.source_id
    where l.received_at >= t.hi - interval '180 days' and l.received_at < t.hi and l.status <> 'invalid'
  ),
  closed as (
    select *, (status = 'won') as won from leads where status in ('won', 'lost', 'do_not_contact')
  ),
  conversed as (
    select tenant_id, pack, count(*)::double precision as n from leads where round_count > 0
    group by tenant_id, pack having count(*) >= 20
  ),
  pack_concepts as (
    select k.tenant_id, k.id as concept_id, k.key
    from kb.concept k join conversed v on v.tenant_id = k.tenant_id
    where k.origin = 'pack' and k.status in ('active', 'dormant') and not k.leaks_outcome
  ),
  concept_w as (
    select l.tenant_id, l.pack, l.lead_id, l.status, p.key, max(coalesce(o.confidence, 1))::double precision as w
    from leads l
    join ai.observation o on o.tenant_id = l.tenant_id and o.lead_id = l.lead_id and o.is_current
    join pack_concepts p on p.tenant_id = o.tenant_id and p.concept_id = o.concept_id
    where l.round_count > 0
    group by l.tenant_id, l.pack, l.lead_id, l.status, p.key
  ),
  contrib (pack, metric, dim, tenant_id, rate, n) as (
    select pack, 'connect', 'cell:' || cell, tenant_id, avg(connected::int)::double precision, count(*)::double precision
    from calls group by pack, cell, tenant_id having count(*) >= 20
    union all
    select pack, 'connect', '', tenant_id, avg(connected::int), count(*)
    from calls group by pack, tenant_id having count(*) >= 20
    union all
    select pack, 'won', 'source_kind:' || kind, tenant_id, avg(won::int), count(*)
    from closed where kind is not null group by pack, kind, tenant_id having count(*) >= 20
    union all
    select pack, 'won', '', tenant_id, avg(won::int), count(*)
    from closed group by pack, tenant_id having count(*) >= 20
    union all
    select v.pack, 'concept_seen', 'concept:' || p.key, v.tenant_id, coalesce(sum(c.w), 0) / v.n, v.n
    from conversed v
    join pack_concepts p on p.tenant_id = v.tenant_id
    left join concept_w c on c.tenant_id = p.tenant_id and c.key = p.key
    group by v.pack, p.key, v.tenant_id, v.n
    union all
    select pack, 'concept_won', 'concept:' || key, tenant_id, sum(w * won::int) / sum(w), sum(w)
    from (select *, status = 'won' as won from concept_w where status in ('won', 'lost', 'do_not_contact')) x
    group by pack, key, tenant_id having sum(w) >= 20
  )
  select pack, metric, dim, p_as_of,
         platform.capped_mean(array_agg(rate order by tenant_id), array_agg(n order by tenant_id), 0.2),
         count(*)
  from contrib
  group by pack, metric, dim
  having count(*) >= 5;
  get diagnostics v_rows = row_count;
  return v_rows;
end $$;

reset role;

-- 집계 전용 역할: 이 함수의 소유자일 뿐이다. 읽는 것은 함수가 쓰는 테이블, 쓰는 것은 초기값 표 하나.
alter function platform.refresh_industry_priors(date) owner to app_aggregate;
grant usage on schema platform, core, ai, kb, app to app_aggregate;
grant select on platform.tenant, core.call, core.lead, core.lead_source, ai.observation, kb.concept to app_aggregate;
grant select, insert on platform.industry_prior to app_aggregate;
grant execute on function core.time_cell(timestamptz, text), platform.capped_mean(double precision[], double precision[], double precision)
  to app_aggregate;
revoke execute on function platform.refresh_industry_priors(date) from public;
grant execute on function platform.refresh_industry_priors(date) to app_platform;
