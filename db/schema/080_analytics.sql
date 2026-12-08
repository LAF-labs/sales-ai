-- 080_analytics.sql
-- 관리자 분석과 AI 채팅이 읽는 뷰.
-- 뷰는 소유자 권한으로 기본 테이블을 읽고, 기본 테이블의 RLS(FORCE)가 그대로 걸린다.
-- 그래서 app_analytics 역할은 뷰만 읽을 수 있고, 뷰를 거쳐도 현재 고객사의 행만 나온다.
-- 뷰에는 이름, 전화번호, 전사 본문을 넣지 않는다.

set role app_owner;

create view analytics.lead_facts as
select
  l.id                 as lead_id,
  l.received_at,
  l.status,
  s.kind               as source_kind,
  s.name               as source_name,
  c.name               as campaign_name,
  c.external_ad_id     as ad_id,
  p.name               as product_name,
  m.id                 as rep_id,
  m.display_name       as rep_name,
  l.assigned_at,
  l.first_call_at,
  extract(epoch from (l.first_call_at - l.received_at))::bigint as first_call_delay_sec,
  l.round_count,
  l.priority_score,
  l.closed_at,
  (l.status = 'won')   as is_won,
  l.won_amount,
  r.label              as outcome_reason
from core.lead l
left join core.lead_source s on s.tenant_id = l.tenant_id and s.id = l.source_id
left join core.campaign    c on c.tenant_id = l.tenant_id and c.id = l.campaign_id
left join core.product     p on p.tenant_id = l.tenant_id and p.id = l.product_id
left join core.membership  m on m.tenant_id = l.tenant_id and m.id = l.assigned_membership_id
left join kb.concept       r on r.tenant_id = l.tenant_id and r.id = l.outcome_reason_id;

create view analytics.call_facts as
select
  k.id            as call_id,
  k.lead_id,
  m.id            as rep_id,
  m.display_name  as rep_name,
  k.started_at,
  k.talk_seconds,
  k.connected,
  k.conversation_class,
  k.round_no,
  k.outcome,
  a.summary       as call_summary
from core.call k
join core.membership m on m.tenant_id = k.tenant_id and m.id = k.membership_id
left join ai.call_analysis a on a.tenant_id = k.tenant_id and a.call_id = k.id and a.is_current;

create view analytics.call_concepts as
select
  o.call_id,
  o.lead_id,
  c.ctype         as concept_type,
  c.key           as concept_key,
  c.label         as concept_label,
  o.confidence,
  o.source
from ai.observation o
join kb.concept c on c.tenant_id = o.tenant_id and c.id = o.concept_id
where o.is_current;

create view analytics.follow_up_facts as
select
  f.id            as follow_up_id,
  f.lead_id,
  f.round_no,
  f.recommended_from,
  f.recommended_to,
  f.recommended_action,
  f.status,
  f.scheduled_at,
  f.within_recommended,
  (f.completed_call_id is not null) as completed
from core.follow_up f;

create view analytics.rep_daily as
select
  d.day,
  m.id            as rep_id,
  m.display_name  as rep_name,
  d.leads_assigned, d.first_calls, d.call_attempts, d.conversations, d.talk_seconds,
  d.won, d.won_on_first_round, d.lost, d.follow_ups_due, d.follow_ups_on_time,
  case when d.first_calls > 0 then d.first_call_delay_sec / d.first_calls end as avg_first_call_delay_sec
from core.rep_daily_stats d
join core.membership m on m.tenant_id = d.tenant_id and m.id = d.membership_id;

-- 고객 카드의 사실 항목. 개인정보 항목은 추출 대상이 될 수 없으므로(core.custom_field_def의 CHECK) 여기에도 없다.
create view analytics.card_facts as
select
  k.contact_id,
  f ->> 'key'                     as fact_key,
  f ->> 'scope'                   as scope,
  f #>> '{value}'                 as value,
  f ->> 'source'                  as source,
  (f ->> 'at')::timestamptz       as observed_at,
  (f ? 'conflict')                as has_conflict
from ai.customer_card k
cross join lateral jsonb_array_elements(k.card -> 'facts') f;

-- 개념 관계 통계의 최신 묶음. 숫자는 kb.relation_stat에서만 온다.
create view analytics.concept_stats as
select
  r.as_of,
  r.window_days,
  r.metric,
  cc.ctype        as context_type,
  cc.key          as context_key,
  cc.label        as context_label,
  sc.key          as talk_track_key,
  sc.label        as talk_track_label,
  r.n_leads,
  r.n_eff,
  r.s_eff,
  r.rate_raw,
  r.rate_shrunk,
  r.prior_rate,
  r.prior_source
from kb.relation_stat r
left join kb.concept cc on cc.tenant_id = r.tenant_id and cc.id = r.context_concept_id
left join kb.concept sc on sc.tenant_id = r.tenant_id and sc.id = r.subject_concept_id
where r.as_of = (select max(r2.as_of) from kb.relation_stat r2 where r2.tenant_id = r.tenant_id);

reset role;

grant select on all tables in schema analytics to app_analytics;
