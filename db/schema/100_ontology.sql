-- 100_ontology.sql
-- 가벼운 온톨로지의 결정론 로직: 관계 통계(kb.relation_stat) 계산과 쉬는 개념(dormant) 전환.
-- 야간 작업이 고객사 컨텍스트(system 역할)로 부른다. 덧셈 갱신이 아니라 매번 전체를 다시 계산하므로
-- 같은 자료에는 같은 결과가 나온다. 규칙의 근거: docs/design/07-build-decisions.md 3장.

set role app_owner;

-- 고객사 기준선을 당길 초기값. 차례대로
--   1) 업종 집계 초기값(platform.industry_prior, ADR 0006): 고객사의 업종에서 기준일 이전 가장 최근 달의 값
--   2) 업종 팩 기본값(content.priors.<metric>_rate): dim이 전체('')일 때만
--   3) 없음(축소하지 않는다)
create or replace function kb.tenant_prior(p_metric text, p_dim text default '', p_as_of date default current_date,
                                           out rate double precision, out source text)
language plpgsql stable as $$
declare
  v_pack text;
begin
  select t.industry_pack_key into v_pack from platform.tenant t where t.id = app.tenant_id();
  select i.rate into rate
  from platform.industry_prior i
  where i.industry_pack_key = v_pack and i.metric = p_metric and i.dim = p_dim and i.as_of <= p_as_of
  order by i.as_of desc
  limit 1;
  if found then
    source := 'industry';
    return;
  end if;
  if p_dim = '' then
    select case when jsonb_typeof(p.content #> array['priors', p_metric || '_rate']) = 'number'
                then (p.content #>> array['priors', p_metric || '_rate'])::double precision end
      into rate
    from platform.industry_pack p
    where p.key = v_pack and p.status = 'active'
    order by p.version desc
    limit 1;
  end if;
  if rate between 0 and 1 then
    source := 'pack';
  else
    rate := null;
    source := 'none';
  end if;
end $$;

-- 관계 통계의 단위: (맥락, 화법, 문의) 한 줄과 그 가중치, 결과. 관계 통계(kb.refresh_relation_stats)와
-- 주간 개선 후보(kb.refresh_loop_candidates, 영업사원별 방향)가 같은 정의를 쓰도록 한 곳에 둔다.
-- 규칙은 아래 kb.refresh_relation_stats의 주석과 같다. 현재 컨텍스트의 고객사만 본다. membership_id는 문의의 현재 담당자.
create or replace function kb.relation_units(p_lo timestamptz, p_hi timestamptz)
returns table (context_id uuid, subject_id uuid, lead_id uuid, membership_id uuid, w double precision,
               closed boolean, won boolean, next_conv boolean, has_t boolean)
language sql stable as $$
  with
  me as (select app.tenant_id() as tenant_id),
  lead_pop as (
    select l.id as lead_id, l.assigned_membership_id as membership_id,
           (l.status in ('won', 'lost') and l.closed_at < p_hi) or l.status = 'do_not_contact' as closed,
           (l.status = 'won' and l.closed_at < p_hi) as won
    from core.lead l
    where l.tenant_id = (select tenant_id from me) and l.received_at >= p_lo and l.received_at < p_hi and l.status <> 'invalid'
  ),
  conv as (
    select k.lead_id, k.started_at
    from core.call k
    join lead_pop p on p.lead_id = k.lead_id
    where k.tenant_id = (select tenant_id from me) and k.conversation_class = 'conversation' and k.started_at < p_hi
  ),
  occ as (
    select o.lead_id, o.concept_id, c.ctype, k.started_at, coalesce(o.confidence, 1)::double precision as w
    from ai.observation o
    join lead_pop p on p.lead_id = o.lead_id
    join kb.concept c on c.tenant_id = o.tenant_id and c.id = o.concept_id
    join core.call k on k.tenant_id = o.tenant_id and k.id = o.call_id
    where o.tenant_id = (select tenant_id from me) and o.is_current and o.created_at < p_hi and k.started_at < p_hi
      and c.status in ('active', 'dormant') and not c.leaks_outcome and c.ctype <> 'outcome_reason'
  ),
  ctx_first as (
    select lead_id, concept_id, min(started_at) as t, max(w) as w
    from occ where ctype <> 'talk_track' group by 1, 2
  ),
  pair_first as (
    select c.lead_id, c.concept_id as context_id, s.concept_id as subject_id, min(s.started_at) as t,
           max(c.w) * max(s.w) as w
    from ctx_first c
    join occ s on s.lead_id = c.lead_id and s.ctype = 'talk_track' and s.started_at >= c.t
    group by 1, 2, 3
  ),
  units as (
    select null::uuid as context_id, null::uuid as subject_id, p.lead_id,
           (select min(v.started_at) from conv v where v.lead_id = p.lead_id) as t, 1::double precision as w
    from lead_pop p
    union all
    select concept_id, null::uuid, lead_id, t, w from ctx_first
    union all
    select context_id, subject_id, lead_id, t, w from pair_first
  ),
  scored as (
    select u.context_id, u.subject_id, u.lead_id, p.membership_id, u.w, p.closed, p.won,
           u.t is not null and exists (select 1 from conv v where v.lead_id = u.lead_id and v.started_at > u.t) as next_conv,
           u.t is not null as has_t
    from units u join lead_pop p on p.lead_id = u.lead_id
  )
  select context_id, subject_id, lead_id, membership_id, w, closed, won, next_conv, has_t from scored
$$;

-- 관계 통계를 as_of(고객사 시간대의 그날 0시) 기준으로 다시 계산한다. 같은 as_of의 이전 결과는 바꿔 넣는다.
--   모집단   접수일이 [as_of - window_days, as_of)인 문의. 잘못된 문의(invalid)는 뺀다.
--   단위     문의 하나. 한 문의는 한 칸에 한 번만 센다.
--   가중치   문의-개념은 그 개념 관찰 확률(confidence, 없으면 1)의 최댓값, 맥락+화법은 두 가중치의 곱, 기준선은 1.
--   won      종결된 문의(성사, 실패, 연락 거부)에서 성사 비율.
--   advanced 기준 시각 뒤에 대화가 또 성립했거나 성사한 비율. 다음 대화나 종결로 결과가 난 문의만 센다.
--            기준 시각은 고객사 기준선이면 첫 대화, 맥락이면 그 개념이 처음 나온 통화, 맥락+화법이면 그 뒤 처음 화법을 쓴 통화.
--   맥락     화법(talk_track)과 결과 사유(outcome_reason)가 아닌 개념. 화법은 맥락이 나온 통화나 그 뒤 통화에서 쓴 것만 센다.
--   제외     결과 뒤에만 나오는 개념(leaks_outcome), 후보와 폐기 개념, 현재 판단이 아닌 관찰.
--   축소     맥락+화법은 맥락으로, 맥락은 고객사로, 고객사는 kb.tenant_prior로 당긴다. m은 settings.stats.shrink_m(기본 20).
create or replace function kb.refresh_relation_stats(p_as_of date default null) returns int
language plpgsql as $$
declare
  v_tenant  uuid := app.tenant_id();
  v_tz      text;
  v_set     jsonb;
  v_as_of   date;
  v_window  int;
  v_m       double precision;
  v_hi      timestamptz;
  v_lo      timestamptz;
  v_rows    int;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '관계 통계는 시스템 작업만 계산한다' using errcode = 'insufficient_privilege';
  end if;
  select t.timezone, t.settings into v_tz, v_set from platform.tenant t where t.id = v_tenant;
  v_as_of  := coalesce(p_as_of, (now() at time zone v_tz)::date);
  v_window := coalesce(core.jsonb_int(v_set #> '{stats,window_days}'), 180);
  v_m      := coalesce((v_set #>> '{stats,shrink_m}')::double precision, 20);
  v_hi     := v_as_of::timestamp at time zone v_tz;
  v_lo     := (v_as_of - v_window)::timestamp at time zone v_tz;

  delete from kb.relation_stat where tenant_id = v_tenant and as_of = v_as_of;

  insert into kb.relation_stat (tenant_id, as_of, window_days, metric, context_concept_id, subject_concept_id,
                                n_leads, n_eff, s_eff, rate_raw, prior_rate, prior_source, m, rate_shrunk, alpha, beta)
  with
  scored as (
    select * from kb.relation_units(v_lo, v_hi)
  ),
  agg as (
    select context_id, subject_id, 'won'::text as metric,
           count(*) filter (where closed) as k,
           coalesce(sum(w) filter (where closed), 0) as n,
           coalesce(sum(w) filter (where closed and won), 0) as s
    from scored group by 1, 2
    union all
    select context_id, subject_id, 'advanced',
           count(*) filter (where has_t and (next_conv or closed)),
           coalesce(sum(w) filter (where has_t and (next_conv or closed)), 0),
           coalesce(sum(w) filter (where has_t and (next_conv or won)), 0)
    from scored group by 1, 2
  ),
  tenant_level as (
    select a.metric, a.k, a.n, a.s, pr.rate as prior, pr.source as prior_source,
           case when pr.rate is null then 0 else v_m end as m
    from agg a cross join lateral kb.tenant_prior(a.metric, '', v_as_of) pr
    where a.context_id is null
  ),
  tenant_rate as (
    select t.*, case when t.n + t.m > 0 then (t.s + t.m * coalesce(t.prior, 0)) / (t.n + t.m) end as shrunk
    from tenant_level t
  ),
  context_rate as (
    select a.metric, a.context_id, a.k, a.n, a.s, t.shrunk as prior,
           case when t.shrunk is null then 'none' else 'tenant' end as prior_source,
           case when t.shrunk is null then 0 else v_m end as m
    from agg a join tenant_rate t on t.metric = a.metric
    where a.context_id is not null and a.subject_id is null
  ),
  context_shrunk as (
    select c.*, case when c.n + c.m > 0 then (c.s + c.m * coalesce(c.prior, 0)) / (c.n + c.m) end as shrunk
    from context_rate c
  ),
  pair_rate as (
    select a.metric, a.context_id, a.subject_id, a.k, a.n, a.s, c.shrunk as prior,
           case when c.shrunk is null then 'none' else 'context' end as prior_source,
           case when c.shrunk is null then 0 else v_m end as m
    from agg a join context_shrunk c on c.metric = a.metric and c.context_id = a.context_id
    where a.subject_id is not null
  ),
  all_rows as (
    select metric, null::uuid as context_id, null::uuid as subject_id, k, n, s, prior, prior_source, m from tenant_level
    union all
    select metric, context_id, null::uuid, k, n, s, prior, prior_source, m from context_rate
    union all
    select metric, context_id, subject_id, k, n, s, prior, prior_source, m from pair_rate
  )
  select v_tenant, v_as_of, v_window, r.metric, r.context_id, r.subject_id,
         r.k, r.n, r.s,
         case when r.n > 0 then r.s / r.n end,
         r.prior, r.prior_source, r.m,
         (r.s + r.m * coalesce(r.prior, 0)) / (r.n + r.m),
         r.s + r.m * coalesce(r.prior, 0),
         (r.n - r.s) + r.m * (1 - coalesce(r.prior, 0))
  from all_rows r
  where r.n + r.m > 0;

  get diagnostics v_rows = row_count;
  return v_rows;
end $$;

-- 쉬는 개념 전환. 판단 질문(Jev)의 개념 목록을 줄여 원가와 잡음을 줄인다.
--   active -> dormant  최근 dormant_after_days(기본 56일) 동안 현재 관찰이 없고, 그만큼 오래된 상태일 때
--   dormant -> active  쉬게 된 뒤 관찰이 다시 생겼을 때(프롬프트의 개념 목록에는 dormant도 그대로 있다)
create or replace function kb.refresh_concept_status(p_now timestamptz default now()) returns int
language plpgsql as $$
declare
  v_tenant uuid := app.tenant_id();
  v_days   int;
  v_n      int := 0;
  v_k      int;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '개념 상태 전환은 시스템 작업만 한다' using errcode = 'insufficient_privilege';
  end if;
  select coalesce(core.jsonb_int(t.settings #> '{stats,dormant_after_days}'), 56) into v_days
  from platform.tenant t where t.id = v_tenant;

  update kb.concept c set status = 'dormant', status_changed_at = p_now
  where c.tenant_id = v_tenant and c.status = 'active'
    and c.status_changed_at < p_now - make_interval(days => v_days)
    and not exists (
      select 1 from ai.observation o
      where o.tenant_id = c.tenant_id and o.concept_id = c.id and o.is_current
        and o.created_at >= p_now - make_interval(days => v_days));
  get diagnostics v_k = row_count;
  v_n := v_n + v_k;

  update kb.concept c set status = 'active', status_changed_at = p_now
  where c.tenant_id = v_tenant and c.status = 'dormant'
    and exists (
      select 1 from ai.observation o
      where o.tenant_id = c.tenant_id and o.concept_id = c.id and o.is_current
        and o.created_at > c.status_changed_at);
  get diagnostics v_k = row_count;
  return v_n + v_k;
end $$;

reset role;
