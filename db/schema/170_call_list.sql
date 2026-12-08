-- 170_call_list.sql
-- 연결률 스냅숏(요일 × 시간대 칸, 계층 축소)과 오늘의 통화 목록.
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 5장

set role app_owner;

-- ---------------------------------------------------------------------------
-- 연결률 스냅숏. 밤마다 as_of(고객사 시간대의 그날 0시) 기준 최근 90일 발신 통화로 다시 만든다. 낮의 목록은 같은 스냅숏을 읽는다.
--   cell = -1  고객사 전체: (연결 + m × 업종 초기값 또는 팩 기본값) / (시도 + m)
--   cell 0~83  칸:          (연결 + m × 칸의 사전값) / (시도 + m)
--              칸의 사전값 = 고객사 전체 × (업종 칸 / 업종 전체). 업종 칸 값이 없으면 고객사 전체.
--              첫날에도 시간대의 차이(업종의 모양)를 쓰고, 자기 통화가 쌓이면 자기 값으로 옮겨 간다.
-- 사전값이 하나도 없으면 고객사 전체는 원래 비율(시도 0이면 0.5)이다.
create table core.connect_stat (
  tenant_id     uuid not null references platform.tenant (id),
  id            uuid not null default app.uuid_v7(),
  as_of         date not null,
  cell          smallint not null check (cell between -1 and 83),
  attempts      int not null check (attempts >= 0),
  connects      int not null check (connects >= 0 and connects <= attempts),
  prior_rate    double precision check (prior_rate between 0 and 1),
  prior_source  text not null check (prior_source in ('industry', 'industry_profile', 'pack', 'tenant', 'none')),
  m             double precision not null check (m >= 0),
  rate          double precision not null check (rate between 0 and 1),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, as_of, cell)
);

create or replace function core.refresh_connect_stat(p_as_of date default null) returns int
language plpgsql as $$
declare
  v_tenant uuid := app.tenant_id();
  v_tz     text;
  v_set    jsonb;
  v_as_of  date;
  v_m      double precision;
  v_hi     timestamptz;
  v_prior  record;
  v_ind_all double precision;
  v_att    int;
  v_con    int;
  v_trate  double precision;
  v_rows   int;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '연결률은 시스템 작업만 계산한다' using errcode = 'insufficient_privilege';
  end if;
  select t.timezone, t.settings into v_tz, v_set from platform.tenant t where t.id = v_tenant;
  v_as_of := coalesce(p_as_of, (now() at time zone v_tz)::date);
  v_m     := coalesce((v_set #>> '{worklist,connect_m}')::double precision, 30);
  v_hi    := v_as_of::timestamp at time zone v_tz;

  delete from core.connect_stat where tenant_id = v_tenant and as_of = v_as_of;

  select count(*), count(*) filter (where c.connected) into v_att, v_con
  from core.call c
  where c.tenant_id = v_tenant and c.direction = 'outbound' and c.started_at >= v_hi - interval '90 days' and c.started_at < v_hi;

  select * into v_prior from kb.tenant_prior('connect', '', v_as_of);
  v_trate := case when v_prior.rate is not null then (v_con + v_m * v_prior.rate) / (v_att + v_m)
                  when v_att > 0 then v_con::double precision / v_att
                  else 0.5 end;
  insert into core.connect_stat (tenant_id, as_of, cell, attempts, connects, prior_rate, prior_source, m, rate)
  values (v_tenant, v_as_of, -1, v_att, v_con, v_prior.rate, v_prior.source,
          case when v_prior.rate is null then 0 else v_m end, v_trate);

  v_ind_all := case when v_prior.source = 'industry' then v_prior.rate end;
  insert into core.connect_stat (tenant_id, as_of, cell, attempts, connects, prior_rate, prior_source, m, rate)
  select v_tenant, v_as_of, g.cell, coalesce(a.att, 0), coalesce(a.con, 0), p.prior, p.src, v_m,
         (coalesce(a.con, 0) + v_m * p.prior) / (coalesce(a.att, 0) + v_m)
  from generate_series(0, 83) g(cell)
  left join (
    select core.time_cell(c.started_at, v_tz) as cell, count(*) as att, count(*) filter (where c.connected) as con
    from core.call c
    where c.tenant_id = v_tenant and c.direction = 'outbound' and c.started_at >= v_hi - interval '90 days' and c.started_at < v_hi
    group by 1
  ) a on a.cell = g.cell
  cross join lateral (
    select case when v_ind_all > 0 and ic.source = 'industry'
                then least(0.99, v_trate * ic.rate / v_ind_all) else v_trate end as prior,
           case when v_ind_all > 0 and ic.source = 'industry' then 'industry_profile' else 'tenant' end as src
    from kb.tenant_prior('connect', 'cell:' || g.cell, v_as_of) ic
  ) p;
  get diagnostics v_rows = row_count;
  return v_rows + 1;
end $$;

-- ---------------------------------------------------------------------------
-- 오늘의 통화 목록. 단은 고정이다.
--   1  확정된 재통화 중 시각이 됐거나 지난 것    확정 시각 순
--   2  첫 통화 전이고 접수 뒤 기한(settings.worklist.new_lead_sla, 기본 5분) 안인 새 문의   접수 시각 순
--   3  나머지 진행 중인 문의. 순서는
--        a) 최소 시도(min_attempts)를 채우지 않은 문의가 먼저
--        b) 지금 칸에서 미연결로 끝난 적이 있는 문의는 뒤로(avoid_failed_cell)
--        c) 기대값 = 연결 확률 × 성사 점수 × 상대 객단가 높은 순
--           연결 확률 = (이 문의의 연결 + 3 × 지금 칸 연결률) / (이 문의의 시도 + 3)  — 칸에서 문의로 한 번 더 축소
--           성사 점수 = priority_score, 없으면 고객사 성사율(관계 통계 → 초기값). 둘 다 없으면 기대값 없음(맨 뒤)
--           상대 객단가 = 상품 단가(product.attributes.unit_value) / 단가가 있는 상품의 평균. 없으면 1
--        d) 접수 시각
-- 빠지는 것: 시각이 아직 안 된 확정 재통화가 있는 문의(그 시각에 1단으로 올라온다), 연락 거부 연락처,
--           마지막 시도 뒤 간격이 지나지 않은 문의(연결됐으면 정책의 min_gap, 미연결이면 retry_gaps의 연속 미연결 차례 값).
-- 영업사원 화면의 조회이므로 담당자 조건을 반드시 건다(색인 lead_rep_worklist, call_by_lead).
create or replace function core.rep_worklist(p_membership_id uuid default null, p_now timestamptz default now())
returns table (seq bigint, tier smallint, lead_id uuid, follow_up_id uuid, due_at timestamptz, priority real,
               attempts int, p_connect double precision, expected_value double precision)
language sql stable as $$
  with
  me as (
    select app.tenant_id() as tenant_id, coalesce(p_membership_id, app.membership_id()) as membership_id,
           coalesce((t.settings #>> '{worklist,new_lead_sla}')::interval, interval '5 minutes') as sla,
           t.timezone as tz, core.time_cell(p_now, t.timezone) as cell, (p_now at time zone t.timezone)::date as today
    from platform.tenant t where t.id = app.tenant_id()
  ),
  cell_rate as (
    select coalesce(
             (select s.rate from core.connect_stat s, me
              where s.tenant_id = me.tenant_id and s.cell = me.cell and s.as_of <= me.today
              order by s.as_of desc limit 1),
             (select r.rate from me, kb.tenant_prior('connect', 'cell:' || me.cell, me.today) r),
             (select r.rate from me, kb.tenant_prior('connect', '', me.today) r),
             0.5) as rate
  ),
  tenant_won as (
    select coalesce(
             (select s.rate_shrunk from kb.relation_stat s, me
              where s.tenant_id = me.tenant_id and s.metric = 'won' and s.context_concept_id is null
                and s.subject_concept_id is null and s.as_of <= me.today
              order by s.as_of desc limit 1),
             (select r.rate from me, kb.tenant_prior('won', '', me.today) r)) as rate
  ),
  value_base as (
    select avg((p.attributes ->> 'unit_value')::double precision) as mean
    from core.product p, me
    where p.tenant_id = me.tenant_id and p.active and jsonb_typeof(p.attributes -> 'unit_value') = 'number'
      and (p.attributes ->> 'unit_value')::double precision > 0
  ),
  open_leads as (
    select l.id, l.status, l.received_at, l.first_call_at, l.priority_score, l.next_action_at, l.product_id,
           coalesce(pol.min_gap, interval '2 hours') as min_gap, coalesce(pol.min_attempts, 3) as min_attempts,
           coalesce(pol.retry_gaps, '["2 hours", "4 hours", "1 day"]') as retry_gaps,
           coalesce(pol.avoid_failed_cell, true) as avoid_failed_cell,
           h.attempts, h.connects, h.last_at, h.last_connected, h.streak, h.failed_here
    from core.lead l
    join me on l.tenant_id = me.tenant_id and l.assigned_membership_id = me.membership_id
    join core.contact c on c.tenant_id = l.tenant_id and c.id = l.contact_id
    left join lateral (
      select p.min_gap, p.min_attempts, p.retry_gaps, p.avoid_failed_cell
      from core.follow_up_policy p
      where p.tenant_id = l.tenant_id and p.active and (p.product_id = l.product_id or p.product_id is null)
      order by p.product_id is null
      limit 1
    ) pol on true
    cross join lateral (
      select count(*)::int as attempts,
             count(*) filter (where x.conn)::int as connects,
             max(x.fin) as last_at,
             (array_agg(x.conn order by x.started_at desc))[1] as last_connected,
             count(*) filter (where not x.conn and x.started_at > coalesce(x.last_conn_at, '-infinity'))::int as streak,
             coalesce(bool_or(not x.conn and x.cell = me.cell), false) as failed_here
      from (
        select k.started_at, coalesce(k.connected, false) as conn, coalesce(k.ended_at, k.started_at) as fin,
               core.time_cell(k.started_at, me.tz) as cell,
               max(k.started_at) filter (where k.connected) over () as last_conn_at
        from core.call k
        where k.tenant_id = l.tenant_id and k.lead_id = l.id and k.direction = 'outbound' and k.started_at <= p_now
      ) x
    ) h
    where l.status in ('assigned', 'in_progress') and not c.do_not_call
  ),
  sched as (
    select f.lead_id, f.id, f.scheduled_at
    from core.follow_up f
    join open_leads o on o.id = f.lead_id
    where f.tenant_id = (select tenant_id from me) and f.status = 'scheduled'
  ),
  due as (
    select distinct on (s.lead_id) s.lead_id, s.id, s.scheduled_at
    from sched s where s.scheduled_at <= p_now
    order by s.lead_id, s.scheduled_at
  ),
  scored as (
    select o.*,
           (o.connects + 3 * (select rate from cell_rate)) / (o.attempts + 3) as p_conn,
           coalesce(o.priority_score::double precision, (select rate from tenant_won)) as win,
           coalesce((select (p.attributes ->> 'unit_value')::double precision from core.product p
                     where p.tenant_id = (select tenant_id from me) and p.id = o.product_id
                       and jsonb_typeof(p.attributes -> 'unit_value') = 'number')
                    / nullif((select mean from value_base), 0), 1) as value_rel,
           o.last_at + case when o.last_connected then o.min_gap
                            else (o.retry_gaps ->> (least(greatest(o.streak, 1), jsonb_array_length(o.retry_gaps)) - 1))::interval
                       end as retry_at
    from open_leads o
  ),
  items as (
    select 1::smallint as tier, d.lead_id, d.id as follow_up_id, d.scheduled_at as due_at, s.priority_score as priority,
           s.attempts, s.p_conn, s.p_conn * s.win * s.value_rel as ev,
           d.scheduled_at as k1, 0 as k2, false as k3, null::double precision as k4, s.received_at as k5
    from due d join scored s on s.id = d.lead_id
    union all
    select 2, s.id, null, s.received_at + me.sla, s.priority_score, s.attempts, s.p_conn, s.p_conn * s.win * s.value_rel,
           s.received_at, 0, false, null, s.received_at
    from scored s cross join me
    where s.status = 'assigned' and s.first_call_at is null and s.received_at >= p_now - me.sla
      and not exists (select 1 from due d where d.lead_id = s.id)
    union all
    select 3, s.id, null, greatest(s.next_action_at, s.retry_at), s.priority_score, s.attempts, s.p_conn,
           s.p_conn * s.win * s.value_rel,
           null, case when s.attempts < s.min_attempts then 0 else 1 end,
           s.avoid_failed_cell and s.failed_here, s.p_conn * s.win * s.value_rel, s.received_at
    from scored s cross join me
    where not exists (select 1 from sched x where x.lead_id = s.id)
      and not (s.status = 'assigned' and s.first_call_at is null and s.received_at >= p_now - me.sla)
      and (s.retry_at is null or s.retry_at <= p_now)
  )
  select row_number() over (order by tier, k1 nulls last, k2, k3, k4 desc nulls last, k5, lead_id) as seq,
         tier, lead_id, follow_up_id, due_at, priority, attempts, p_conn, ev
  from items
  order by seq
$$;

reset role;

call app.rls_tenant_write_guard('core.connect_stat', 'app.is_system()');
