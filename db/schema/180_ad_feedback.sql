-- 180_ad_feedback.sql
-- 광고 피드백: 문의 단계 사건을 SQL이 만들고, 전송은 작업 큐(ad_feedback.send)의 어댑터가 한다. AI 원가는 0원이다.
-- 근거: docs/design/08-pipeline-and-loop-decisions.md 8장
-- 매체의 전송 형식(사건 이름, 행동 출처, 리드 id 칸)은 어댑터에서 정하고, 구현할 때 매체 공식 문서로 다시 확인한다.

set role app_owner;

-- 단계: received(접수) → connected(연결) → qualified(대화 성립) → in_progress(2차 대화, 상담 진행) → won(성사)
create or replace function core.ad_stage_rank(p_stage text) returns int
language sql immutable parallel safe as $$
  select array_position(array['received', 'connected', 'qualified', 'in_progress', 'won'], p_stage)
$$;

-- 같은 문의의 같은 단계는 한 번만. external_lead_id는 매체가 준 리드 id(숫자 15~17자리)이고 개인정보가 아니다.
create table core.ad_feedback_event (
  tenant_id         uuid not null references platform.tenant (id),
  id                uuid not null default app.uuid_v7(),
  lead_id           uuid not null,
  source_id         uuid not null,
  external_lead_id  text not null check (external_lead_id ~ '^[0-9]{15,17}$'),
  stage             text not null check (core.ad_stage_rank(stage) is not null),
  occurred_at       timestamptz not null,
  status            text not null default 'pending' check (status in ('pending', 'sent', 'failed', 'skipped')),
  attempts          int  not null default 0 check (attempts >= 0),
  response_code     text check (response_code ~ '^[A-Za-z0-9_.:-]{1,40}$'),   -- 응답 코드만(본문은 남기지 않는다)
  sent_at           timestamptz,
  created_at        timestamptz not null default now(),
  primary key (id),
  unique (tenant_id, id),
  unique (tenant_id, lead_id, stage),
  foreign key (tenant_id, lead_id)   references core.lead (tenant_id, id),
  foreign key (tenant_id, source_id) references core.lead_source (tenant_id, id),
  check ((status = 'sent') = (sent_at is not null))
);
create index ad_feedback_pending on core.ad_feedback_event (tenant_id, occurred_at) where status in ('pending', 'failed');

-- 빠진 사건을 만든다. 이미 있는 사건은 건드리지 않는다(같은 자료면 같은 결과). 만든 개수를 돌려준다.
-- 매체 리드(유입 경로 kind = meta_lead_ads, 리드 id가 형식에 맞는 문의)만 대상이다.
--   connected    첫 연결 발신 통화의 시각
--   qualified    첫 대화 성립 통화(conversation_class = conversation)
--   in_progress  2차 대화(round_no = 2) 통화
--   won          성사 종결 시각
create or replace function core.refresh_ad_feedback_events(p_until timestamptz default now()) returns int
language plpgsql as $$
declare
  v_tenant uuid := app.tenant_id();
  v_rows   int;
begin
  if v_tenant is null or not app.is_system() then
    raise exception '광고 사건은 시스템 작업만 만든다' using errcode = 'insufficient_privilege';
  end if;
  insert into core.ad_feedback_event (tenant_id, lead_id, source_id, external_lead_id, stage, occurred_at)
  select v_tenant, e.lead_id, e.source_id, e.external_id, e.stage, e.at
  from (
    select l.id as lead_id, l.source_id, l.external_id, x.stage, x.at
    from core.lead l
    join core.lead_source s on s.tenant_id = l.tenant_id and s.id = l.source_id and s.kind = 'meta_lead_ads'
    cross join lateral (
      select 'received' as stage, l.received_at as at
      union all
      select 'connected', min(k.started_at) from core.call k
      where k.tenant_id = l.tenant_id and k.lead_id = l.id and k.direction = 'outbound' and k.connected
      union all
      select 'qualified', min(k.started_at) from core.call k
      where k.tenant_id = l.tenant_id and k.lead_id = l.id and k.conversation_class = 'conversation'
      union all
      select 'in_progress', min(k.started_at) from core.call k
      where k.tenant_id = l.tenant_id and k.lead_id = l.id and k.conversation_class = 'conversation' and k.round_no = 2
      union all
      select 'won', l.closed_at where l.status = 'won'
    ) x
    where l.tenant_id = v_tenant and l.external_id ~ '^[0-9]{15,17}$' and x.at is not null and x.at <= p_until
  ) e
  on conflict (tenant_id, lead_id, stage) do nothing;
  get diagnostics v_rows = row_count;
  return v_rows;
end $$;

-- 최적화 단계: 최근 90일 접수 문의 가운데 접수 뒤 28일이 지난 것에서, 28일 안에 그 단계에 도달한 비율이 1~40%인
-- 단계 중 가장 깊은 것. 매체가 학습할 만큼 드물지 않고 성과와 가까운 단계를 고른다. 없으면 행이 없다.
create or replace function core.ad_optimization_stage(p_as_of date default null)
returns table (stage text, reach_rate double precision, n_leads int)
language sql stable as $$
  with
  me as (
    select t.id as tenant_id,
           (coalesce(p_as_of, (now() at time zone t.timezone)::date))::timestamp at time zone t.timezone as hi
    from platform.tenant t where t.id = app.tenant_id()
  ),
  pop as (
    select l.id, l.received_at
    from core.lead l
    join core.lead_source s on s.tenant_id = l.tenant_id and s.id = l.source_id and s.kind = 'meta_lead_ads'
    cross join me
    where l.tenant_id = me.tenant_id and l.status <> 'invalid' and l.external_id ~ '^[0-9]{15,17}$'
      and l.received_at >= me.hi - interval '90 days' and l.received_at < me.hi - interval '28 days'
  ),
  reach as (
    select e.stage, count(distinct e.lead_id) as n
    from core.ad_feedback_event e
    join pop p on p.id = e.lead_id
    where e.tenant_id = (select tenant_id from me) and e.occurred_at < p.received_at + interval '28 days'
    group by e.stage
  ),
  rates as (
    select r.stage, r.n::double precision / nullif((select count(*) from pop), 0) as rate, (select count(*) from pop)::int as n
    from reach r
  )
  select stage, rate, n from rates
  where rate between 0.01 and 0.40
  order by core.ad_stage_rank(stage) desc
  limit 1
$$;

-- 전송 결과 기록. 응답 코드만 남긴다.
create or replace function core.mark_ad_feedback_sent(p_event uuid, p_ok boolean, p_code text) returns void
language plpgsql as $$
begin
  if not app.is_system() then
    raise exception '광고 사건 전송은 시스템 작업만 기록한다' using errcode = 'insufficient_privilege';
  end if;
  update core.ad_feedback_event
     set status = case when p_ok then 'sent' else 'failed' end,
         attempts = attempts + 1,
         response_code = p_code,
         sent_at = case when p_ok then now() end
   where id = p_event and tenant_id = app.tenant_id() and status in ('pending', 'failed');
end $$;

reset role;

call app.rls('core.ad_feedback_event', '(select app.can_configure()) or (select app.can_curate())', '(select app.is_system())');
