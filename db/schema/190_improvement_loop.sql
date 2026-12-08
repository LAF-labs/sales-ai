-- 190_improvement_loop.sql
-- 주간 개선 후보. 우연한 차이를 개선안으로 올리지 않도록 숫자는 모두 SQL이 정한다. 모델(Opus 배치)은 고른 후보의
-- 통화 구간을 읽고 근거 문장만 쓰며, 개선안(kb.proposal)은 리더가 승인한다.
--   1) 후보     관계 통계(kb.relation_stat)의 맥락+화법 칸 중 유효 문의(n_eff) 30 이상
--   2) 비교     그 화법을 쓴 문의 vs 같은 맥락에서 쓰지 않은 문의(맥락 칸 - 맥락+화법 칸). 두 비율의 z 검정, 양측 p값
--   3) 다중 비교 그 주 후보 전체에 Benjamini–Hochberg(FDR 10%)
--   4) 영업사원별 표본(양쪽 5 이상)이 있는 영업사원이 2명 이상이고, 그 3분의 2 이상에서 방향이 같아야 한다
--   5) 상한     주 5건(settings.loop.weekly_cap). |효과| × 유효 표본 순
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 6장

set role app_owner;

-- 표준 정규 누적분포. Abramowitz–Stegun 7.1.26(오차 1.5e-7)로 erf를 근사한다.
create or replace function kb.norm_cdf(z double precision) returns double precision
language sql immutable parallel safe as $$
  select case when z is null then null else
    0.5 * (1 + sign(z) * (1 - (((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t - 0.284496736) * t + 0.254829592) * t)
                              * exp(-x * x)))
  end
  from (select abs(z) / sqrt(2.0) as x) a
  cross join lateral (select 1 / (1 + 0.3275911 * a.x) as t) b
$$;

create table kb.loop_candidate (
  tenant_id           uuid not null references platform.tenant (id),
  id                  uuid not null default app.uuid_v7(),
  as_of               date not null,
  metric              text not null check (metric in ('won', 'advanced')),
  context_concept_id  uuid not null,
  subject_concept_id  uuid not null,
  n_eff               double precision not null,
  rate                double precision not null check (rate between 0 and 1),
  baseline_n_eff      double precision not null,
  baseline_rate       double precision not null check (baseline_rate between 0 and 1),
  diff                double precision not null,
  z                   double precision not null,
  p_value             double precision not null check (p_value between 0 and 1),
  bh_rank             int not null,
  bh_pass             boolean not null,
  reps_with_sample    int not null,
  reps_agree          int not null,
  rep_pass            boolean not null,
  selected            boolean not null,
  select_rank         int,
  proposal_id         uuid,
  created_at          timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, as_of, metric, context_concept_id, subject_concept_id),
  foreign key (tenant_id, context_concept_id) references kb.concept (tenant_id, id),
  foreign key (tenant_id, subject_concept_id) references kb.concept (tenant_id, id),
  foreign key (tenant_id, proposal_id)        references kb.proposal (tenant_id, id),
  check (selected = (select_rank is not null)),
  check (not selected or (bh_pass and rep_pass))
);

-- as_of의 관계 통계로 그 주 후보를 다시 만든다. 같은 as_of의 이전 결과는 바꿔 넣는다(개선안이 붙은 것은 남긴다).
create or replace function kb.refresh_loop_candidates(p_as_of date) returns int
language plpgsql as $$
declare
  v_tenant uuid := app.tenant_id();
  v_tz     text;
  v_set    jsonb;
  v_window int;
  v_min_n  double precision;
  v_q      double precision;
  v_cap    int;
  v_hi     timestamptz;
  v_lo     timestamptz;
  v_rows   int;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '개선 후보는 시스템 작업만 만든다' using errcode = 'insufficient_privilege';
  end if;
  select t.timezone, t.settings into v_tz, v_set from platform.tenant t where t.id = v_tenant;
  v_window := coalesce(core.jsonb_int(v_set #> '{stats,window_days}'), 180);
  v_min_n  := coalesce((v_set #>> '{loop,min_n}')::double precision, 30);
  v_q      := coalesce((v_set #>> '{loop,fdr}')::double precision, 0.10);
  v_cap    := coalesce(core.jsonb_int(v_set #> '{loop,weekly_cap}'), 5);
  v_hi     := p_as_of::timestamp at time zone v_tz;
  v_lo     := (p_as_of - v_window)::timestamp at time zone v_tz;

  delete from kb.loop_candidate where tenant_id = v_tenant and as_of = p_as_of and proposal_id is null;

  insert into kb.loop_candidate (tenant_id, as_of, metric, context_concept_id, subject_concept_id, n_eff, rate,
                                 baseline_n_eff, baseline_rate, diff, z, p_value, bh_rank, bh_pass,
                                 reps_with_sample, reps_agree, rep_pass, selected, select_rank)
  with
  pairs as (
    select p.metric, p.context_concept_id as ctx, p.subject_concept_id as sub, p.n_eff as n1, p.s_eff as s1,
           c.n_eff - p.n_eff as n0, c.s_eff - p.s_eff as s0
    from kb.relation_stat p
    join kb.relation_stat c on c.tenant_id = p.tenant_id and c.as_of = p.as_of and c.metric = p.metric
                           and c.context_concept_id = p.context_concept_id and c.subject_concept_id is null
    where p.tenant_id = v_tenant and p.as_of = p_as_of and p.subject_concept_id is not null and p.n_eff >= v_min_n
  ),
  tested as (
    select x.*, x.s1 / x.n1 as r1, least(1, greatest(x.s0, 0) / x.n0) as r0,
           (x.s1 / x.n1 - greatest(x.s0, 0) / x.n0)
             / nullif(sqrt(((x.s1 + greatest(x.s0, 0)) / (x.n1 + x.n0)) * (1 - (x.s1 + greatest(x.s0, 0)) / (x.n1 + x.n0))
                           * (1 / x.n1 + 1 / x.n0)), 0) as z
    from pairs x
    where x.n0 >= 10
  ),
  pvals as (
    select t.*, coalesce(t.z, 0) as zz, least(1, greatest(0, 2 * (1 - kb.norm_cdf(abs(coalesce(t.z, 0)))))) as p,
           row_number() over (order by least(1, greatest(0, 2 * (1 - kb.norm_cdf(abs(coalesce(t.z, 0)))))), t.ctx, t.sub, t.metric) as rk,
           count(*) over () as m
    from tested t
  ),
  bh as (
    select v.*, v.rk <= coalesce((select max(w.rk) from pvals w where w.p <= w.rk::double precision / w.m * v_q), 0) as bh_pass
    from pvals v
  ),
  -- 영업사원별 방향: 같은 단위 정의(kb.relation_units)를 담당자별로 모은다.
  units as (
    select * from kb.relation_units(v_lo, v_hi)
  ),
  unit_metric as (
    select u.context_id, u.subject_id, u.membership_id, 'won'::text as metric, u.w,
           u.closed as counted, u.closed and u.won as success
    from units u
    union all
    select u.context_id, u.subject_id, u.membership_id, 'advanced', u.w,
           u.has_t and (u.next_conv or u.closed), u.has_t and (u.next_conv or u.won)
    from units u
  ),
  rep_cells as (
    select b.metric, b.ctx, b.sub, m.membership_id,
           sum(m.w) filter (where m.subject_id = b.sub and m.counted) as n1,
           sum(m.w) filter (where m.subject_id = b.sub and m.success) as s1,
           sum(m.w) filter (where m.subject_id is null and m.counted) as nc,
           sum(m.w) filter (where m.subject_id is null and m.success) as sc
    from bh b
    join unit_metric m on m.metric = b.metric and m.context_id = b.ctx and (m.subject_id = b.sub or m.subject_id is null)
    where m.membership_id is not null
    group by b.metric, b.ctx, b.sub, m.membership_id
  ),
  rep_dir as (
    select r.metric, r.ctx, r.sub,
           count(*) as reps,
           count(*) filter (where sign(coalesce(r.s1, 0) / r.n1 - greatest(coalesce(r.sc, 0) - coalesce(r.s1, 0), 0) / (r.nc - r.n1))
                                  = sign(b.zz) and b.zz <> 0) as agree
    from rep_cells r
    join bh b on b.metric = r.metric and b.ctx = r.ctx and b.sub = r.sub
    where r.n1 >= 5 and r.nc - r.n1 >= 5
    group by r.metric, r.ctx, r.sub
  ),
  judged as (
    select b.*, coalesce(d.reps, 0) as reps, coalesce(d.agree, 0) as agree,
           coalesce(d.reps, 0) >= 2 and coalesce(d.agree, 0) * 3 >= coalesce(d.reps, 0) * 2 as rep_pass
    from bh b left join rep_dir d on d.metric = b.metric and d.ctx = b.ctx and d.sub = b.sub
  ),
  ranked as (
    select j.*, case when j.bh_pass and j.rep_pass
                     then row_number() over (partition by (j.bh_pass and j.rep_pass)
                                             order by abs(j.r1 - j.r0) * j.n1 desc, j.p, j.ctx, j.sub, j.metric) end as sel
    from judged j
  )
  select v_tenant, p_as_of, r.metric, r.ctx, r.sub, r.n1, r.r1, r.n0, r.r0, r.r1 - r.r0, r.zz, r.p, r.rk, r.bh_pass,
         r.reps, r.agree, r.rep_pass, coalesce(r.sel <= v_cap, false), case when r.sel <= v_cap then r.sel end
  from ranked r
  on conflict (tenant_id, as_of, metric, context_concept_id, subject_concept_id) do nothing;
  get diagnostics v_rows = row_count;
  return v_rows;
end $$;

reset role;

call app.rls('kb.loop_candidate', '(select app.can_curate())', '(select app.is_system())');
