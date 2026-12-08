-- 120_scheduling.sql
-- 다음 통화 시점과 오늘의 통화 목록. 모델은 정규화 슬롯(core.slot_is_valid)만 내고 날짜와 순서는 여기서 정한다.
-- 근거: docs/design/07-build-decisions.md 5장. 모든 결과는 권장이고 일정 확정은 영업사원이 한다(core.follow_up의 CHECK).

set role app_owner;

-- 시간대 이름의 기본 구간(고객사 시간대의 현지 시각). any는 그날의 통화 가능 시간이다.
create or replace function core.part_window(p_part text, out from_t time, out to_t time)
language sql immutable parallel safe as $$
  select case p_part when 'morning' then '09:00' when 'lunch' then '12:00' when 'afternoon' then '13:30'
                     when 'evening' then '18:00' when 'night' then '21:00' end::time,
         case p_part when 'morning' then '12:00' when 'lunch' then '13:30' when 'afternoon' then '18:00'
                     when 'evening' then '21:00' when 'night' then '23:00' end::time
$$;

-- 통화 가능 시간(core.follow_up_policy.call_hours)을 읽는다. {"start": "09:00", "end": "20:00", "days": [1, 2, 3, 4, 5]}
create or replace function core.call_hours(p_call_hours jsonb, out start_t time, out end_t time, out days int[])
language sql immutable parallel safe as $$
  select coalesce((p_call_hours ->> 'start')::time, '09:00'),
         coalesce((p_call_hours ->> 'end')::time, '20:00'),
         coalesce((select array_agg(core.jsonb_int(d)) from jsonb_array_elements(p_call_hours -> 'days') d), '{1,2,3,4,5}')
$$;

-- 슬롯 하나를 구간으로 바꾼다. 항상 한 행을 돌려준다.
--   p_ref         고객이 말한 통화의 끝 시각(상대 표현의 기준)
--   window        [window_from, window_to). 풀 수 없으면 둘 다 null
--   flags         invalid           형식이 틀렸거나 없는 날짜(2월 30일)
--                 no_request        날도 시각도 없음
--                 rolled_next_week  "이번 주 목요일"이 이미 지나 다음 주로 옮김
--                 rolled_year       지난 날짜라 내년으로 옮김
--                 day_assumed       날이 없어 오늘이나 다음 날로 읽음, 또는 여러 날 구간에서 첫날을 고름
--                 ampm_assumed      오전/오후 없이 1~7시라 오후로 읽음
--                 in_past           구간이 이미 지남
--                 before_min_gap    정책의 최소 간격보다 이름
--                 beyond_max_gap    정책의 최대 간격보다 늦음(리더 확인 필요)
--                 outside_call_hours 통화 가능 시간과 겹치지 않음
--                 holiday           공휴일(하루짜리 구간일 때)
-- 고객이 직접 말한 시간은 정책 밖이어도 버리지 않고 표시만 붙인다. 정하는 것은 영업사원이다.
create or replace function core.resolve_slot(
  p_slot jsonb, p_ref timestamptz, p_tz text, p_call_hours jsonb,
  p_min_gap interval, p_max_gap interval, p_country text default 'KR',
  out window_from timestamptz, out window_to timestamptz, out flags text[])
language plpgsql stable as $$
declare
  v_ref     timestamp := p_ref at time zone p_tz;
  v_today   date := (p_ref at time zone p_tz)::date;
  v_dow     int  := extract(isodow from (p_ref at time zone p_tz))::int;
  v_kind    text := p_slot #>> '{day,kind}';
  v_part    text := p_slot ->> 'part';
  v_approx  boolean := (p_slot ->> 'approx')::boolean;
  v_has_t   boolean := coalesce(jsonb_typeof(p_slot -> 'time'), 'null') <> 'null';
  v_hour    int;
  v_min     int;
  v_d_from  date;
  v_d_to    date;
  v_exact   timestamp;          -- 시각까지 정해진 경우의 현지 시각
  v_from    timestamp;
  v_to      timestamp;
  v_pw      record;
  v_ch      record;
  v_n       int;
  v_m       int;
  v_y       int;
  v_d       date;
  v_overlap boolean := false;
begin
  flags := '{}';
  if not core.slot_is_valid(p_slot) then
    flags := array['invalid'];
    return;
  end if;
  select * into v_ch from core.call_hours(p_call_hours);

  if v_has_t then
    v_hour := core.jsonb_int(p_slot #> '{time,hour}');
    v_min  := core.jsonb_int(p_slot #> '{time,minute}');
    if v_part in ('afternoon', 'evening', 'night') and v_hour between 1 and 11 then
      v_hour := v_hour + 12;
    elsif v_part = 'lunch' and v_hour between 1 and 2 then
      v_hour := v_hour + 12;
    elsif v_part = 'any' and v_hour between 1 and 7 then
      v_hour := v_hour + 12;
      flags := array_append(flags, 'ampm_assumed');
    end if;
  end if;

  -- 1. 날
  case v_kind
    when 'weekday' then
      v_n := core.jsonb_int(p_slot #> '{day,weekday}');
      case p_slot #>> '{day,week}'
        when 'this' then
          v_d_from := v_today + (v_n - v_dow);
          if v_d_from < v_today then
            v_d_from := v_d_from + 7;
            flags := array_append(flags, 'rolled_next_week');
          end if;
        when 'next' then
          v_d_from := v_today - (v_dow - 1) + 7 + (v_n - 1);
        else
          v_d_from := v_today + ((v_n - v_dow + 6) % 7) + 1;
      end case;
      v_d_to := v_d_from;
    when 'relative' then
      v_n := core.jsonb_int(p_slot #> '{day,amount}');
      case p_slot #>> '{day,unit}'
        when 'minute' then v_exact := v_ref + make_interval(mins => v_n);
        when 'hour'   then v_exact := v_ref + make_interval(hours => v_n);
        when 'day'    then v_d_from := v_today + v_n;
        when 'week'   then v_d_from := v_today + 7 * v_n;
        else               v_d_from := (v_today + make_interval(months => v_n))::date;
      end case;
      if v_exact is not null then
        v_d_from := v_exact::date;
        v_has_t := false;   -- 시각은 v_exact가 이미 정했다
      end if;
      v_d_to := v_d_from;
    when 'date' then
      v_n := core.jsonb_int(p_slot #> '{day,day}');
      v_m := core.jsonb_int(p_slot #> '{day,month}');
      v_y := extract(year from v_today)::int;
      begin
        if v_m is null then
          v_d_from := make_date(v_y, extract(month from v_today)::int, v_n);
          if v_d_from < v_today then
            v_d := (date_trunc('month', v_today) + interval '1 month')::date;
            v_d_from := make_date(extract(year from v_d)::int, extract(month from v_d)::int, v_n);
          end if;
        else
          v_d_from := make_date(v_y, v_m, v_n);
          if v_d_from < v_today then
            v_d_from := make_date(v_y + 1, v_m, v_n);
            flags := array_append(flags, 'rolled_year');
          end if;
        end if;
      exception when datetime_field_overflow then
        flags := array['invalid'];
        return;
      end;
      v_d_to := v_d_from;
    when 'period' then
      case p_slot #>> '{day,period}'
        when 'weekend' then
          v_d_from := greatest(v_today, v_today + (6 - v_dow));
          v_d_to   := v_today + (7 - v_dow);
        when 'this_week' then
          v_d_from := v_today;
          v_d_to   := v_today + (7 - v_dow);
        when 'next_week' then
          v_d_from := v_today - (v_dow - 1) + 7;
          v_d_to   := v_d_from + 6;
        when 'month_start' then
          v_d := date_trunc('month', v_today)::date;
          if extract(day from v_today) > 10 then v_d := (v_d + interval '1 month')::date; end if;
          v_d_from := greatest(v_today, v_d);
          v_d_to   := v_d + 9;
        when 'month_mid' then
          v_d := date_trunc('month', v_today)::date;
          if extract(day from v_today) > 20 then v_d := (v_d + interval '1 month')::date; end if;
          v_d_from := greatest(v_today, v_d + 10);
          v_d_to   := v_d + 19;
        when 'month_end' then
          v_d := date_trunc('month', v_today)::date;
          v_d_from := greatest(v_today, v_d + 20);
          v_d_to   := (v_d + interval '1 month - 1 day')::date;
        else -- next_month
          v_d_from := (date_trunc('month', v_today) + interval '1 month')::date;
          v_d_to   := (date_trunc('month', v_today) + interval '2 months - 1 day')::date;
      end case;
    else -- none
      if not v_has_t and v_part = 'any' then
        flags := array['no_request'];
        return;
      end if;
      v_d_from := v_today;
      if v_has_t and v_today + make_time(v_hour, v_min, 0) <= v_ref then
        v_d_from := v_today + 1;
      elsif not v_has_t and v_today + (core.part_window(v_part)).to_t <= v_ref then
        v_d_from := v_today + 1;
      end if;
      v_d_to := v_d_from;
      flags := array_append(flags, 'day_assumed');
  end case;

  -- 2. 시각
  if v_exact is null and v_has_t then
    v_d := v_d_from;
    if v_d_to > v_d_from then
      -- 여러 날 구간에 시각만 있으면 그 시각이 아직 오지 않은 첫 통화일
      v_d := null;
      for v_n in 0 .. (v_d_to - v_d_from) loop
        if v_d_from + v_n + make_time(v_hour, v_min, 0) > v_ref
           and extract(isodow from v_d_from + v_n)::int = any (v_ch.days) then
          v_d := v_d_from + v_n;
          exit;
        end if;
      end loop;
      v_d := coalesce(v_d, v_d_from);
      flags := array_append(flags, 'day_assumed');
    end if;
    v_exact := v_d + make_time(v_hour, v_min, 0);
  end if;

  if v_exact is not null then
    if v_approx then
      v_from := v_exact - interval '15 minutes';
      v_to   := v_exact + interval '45 minutes';
    else
      v_from := v_exact;
      v_to   := v_exact + interval '30 minutes';
    end if;
  else
    if v_part = 'any' then
      v_from := v_d_from + v_ch.start_t;
      v_to   := v_d_to + v_ch.end_t;
    else
      select * into v_pw from core.part_window(v_part);
      v_from := v_d_from + v_pw.from_t;
      v_to   := v_d_to + v_pw.to_t;
    end if;
  end if;

  -- 오늘 이미 시작한 구간은 지금부터
  if v_from < v_ref and v_to > v_ref then
    v_from := v_ref;
  end if;

  window_from := v_from at time zone p_tz;
  window_to   := v_to at time zone p_tz;

  -- 3. 표시
  if window_to <= p_ref then
    flags := array_append(flags, 'in_past');
  end if;
  if window_from < p_ref + p_min_gap then
    flags := array_append(flags, 'before_min_gap');
  end if;
  if window_from > p_ref + p_max_gap then
    flags := array_append(flags, 'beyond_max_gap');
  end if;
  for v_n in 0 .. (v_to::date - v_from::date) loop
    v_d := v_from::date + v_n;
    if extract(isodow from v_d)::int = any (v_ch.days)
       and not exists (select 1 from platform.holiday h where h.country = p_country and h.day = v_d)
       and greatest(v_from, v_d + v_ch.start_t) < least(v_to, v_d + v_ch.end_t) then
      v_overlap := true;
      exit;
    end if;
  end loop;
  if not v_overlap then
    flags := array_append(flags, 'outside_call_hours');
  end if;
  if v_from::date = (v_to - interval '1 microsecond')::date
     and exists (select 1 from platform.holiday h where h.country = p_country and h.day = v_from::date) then
    flags := array_append(flags, 'holiday');
  end if;
end $$;

-- 문의에 적용되는 재통화 정책: 상품 전용 정책이 있으면 그것, 없으면 고객사 기본 정책.
create or replace function core.policy_for_lead(p_lead_id uuid) returns core.follow_up_policy
language sql stable as $$
  select p.*
  from core.lead l
  join core.follow_up_policy p
    on p.tenant_id = l.tenant_id and p.active
   and (p.product_id = l.product_id or p.product_id is null)
  where l.tenant_id = app.tenant_id() and l.id = p_lead_id
  order by (p.product_id is null), p.version desc
  limit 1
$$;

-- 통화 한 건 뒤의 재통화 후보. 순서는 고정이다:
--   1. customer_request  고객이 말한 시간(ai.call_analysis.callback_slot)
--   2. after_commitment  약속한 일의 때가 지난 뒤(그 끝 + 최소 간격)의 첫 통화 가능 시간
--   3. policy_default    정책의 차수별 기본 간격 뒤 첫 통화일의 통화 가능 시간 칸 세 개
-- 차수가 다 찼으면 close 하나, 연락 거부면 stop_contact 하나, 종결된 문의면 없음.
-- score는 연결 확률이 들어올 자리다(통화 목록과 연결 확률 영역). 비어 있으면 칸을 하루에 고르게 펼쳐 고른다
-- (같은 시간대만 권하면 연결 확률을 배울 자료가 한쪽으로 쏠린다).
create or replace function core.follow_up_candidates(p_call_id uuid)
returns table (rank int, basis text, recommended_action text,
               window_from timestamptz, window_to timestamptz, flags text[], score double precision)
language plpgsql stable as $$
declare
  v_call    record;
  v_lead    record;
  v_pol     core.follow_up_policy;
  v_tz      text;
  v_country text;
  v_ref     timestamptz;
  v_slot    jsonb;
  v_res     record;
  v_gaps    int;
  v_gap     interval;
  v_target  timestamptz;
  v_day     date;
  v_ch      record;
  v_blocks  timestamp[];
  v_pick    int[];
  v_i       int;
  v_rank    int := 0;
  v_item    jsonb;
begin
  select k.id, k.lead_id, coalesce(k.ended_at, k.started_at) as ref into v_call
  from core.call k where k.tenant_id = app.tenant_id() and k.id = p_call_id;
  if not found then
    return;
  end if;
  select l.id, l.status, l.round_count, l.max_rounds_override, c.do_not_call into v_lead
  from core.lead l join core.contact c on c.tenant_id = l.tenant_id and c.id = l.contact_id
  where l.tenant_id = app.tenant_id() and l.id = v_call.lead_id;
  select t.timezone, coalesce(t.settings ->> 'holiday_country', 'KR') into v_tz, v_country
  from platform.tenant t where t.id = app.tenant_id();
  v_pol := core.policy_for_lead(v_call.lead_id);
  v_ref := v_call.ref;

  if v_lead.do_not_call or v_lead.status = 'do_not_contact' then
    return query select 1, 'do_not_contact'::text, 'stop_contact'::text, null::timestamptz, null::timestamptz, '{}'::text[], null::double precision;
    return;
  end if;
  if v_lead.status in ('won', 'lost', 'invalid') then
    return;
  end if;
  if v_pol.id is null then
    return;
  end if;
  if v_lead.round_count >= coalesce(v_lead.max_rounds_override, v_pol.max_rounds) then
    return query select 1, 'max_rounds'::text, 'close'::text, null::timestamptz, null::timestamptz, '{}'::text[], null::double precision;
    return;
  end if;

  -- 1. 고객이 말한 시간
  select a.callback_slot -> 'slot', a.commitments into v_slot, v_item
  from ai.call_analysis a where a.tenant_id = app.tenant_id() and a.call_id = p_call_id and a.is_current;
  if v_slot is not null then
    select * into v_res from core.resolve_slot(v_slot, v_ref, v_tz, v_pol.call_hours, v_pol.min_gap, v_pol.max_gap, v_country);
    if v_res.window_from is not null then
      v_rank := v_rank + 1;
      return query select v_rank, 'customer_request'::text, 'call'::text, v_res.window_from, v_res.window_to, v_res.flags, null::double precision;
    end if;
  end if;

  select * into v_ch from core.call_hours(v_pol.call_hours);

  -- 2. 약속한 일 뒤: 슬롯이 있는 첫 약속
  select e -> 'slot' into v_slot
  from jsonb_array_elements(coalesce(v_item, '[]')) with ordinality t(e, ord)
  where core.slot_is_valid(e -> 'slot')
  order by ord limit 1;
  if v_slot is not null then
    select * into v_res from core.resolve_slot(v_slot, v_ref, v_tz, v_pol.call_hours, interval '0', v_pol.max_gap, v_country);
    if v_res.window_to is not null then
      v_target := greatest(v_res.window_to, v_ref) + v_pol.min_gap;
      v_day := core.next_call_day((v_target at time zone v_tz)::date, v_pol.call_hours, v_country);
      if v_day is not null then
        v_rank := v_rank + 1;
        return query
          select v_rank, 'after_commitment'::text, 'call'::text,
                 greatest(v_target, (v_day + v_ch.start_t) at time zone v_tz),
                 (v_day + v_ch.end_t) at time zone v_tz,
                 case when (v_day + v_ch.end_t) at time zone v_tz <= v_target then array['in_past'] else '{}'::text[] end,
                 null::double precision;
      end if;
    end if;
  end if;

  -- 3. 정책 기본 간격
  v_gaps := jsonb_array_length(v_pol.default_gaps);
  v_gap := (v_pol.default_gaps ->> (least(greatest(v_lead.round_count, 1), v_gaps) - 1))::interval;
  v_target := v_ref + greatest(v_gap, v_pol.min_gap);
  v_day := core.next_call_day((v_target at time zone v_tz)::date, v_pol.call_hours, v_country);
  if v_day is null then
    return;
  end if;
  -- 통화 가능 시간을 2시간 칸으로 나누고, 기준 시각 뒤의 칸만 남긴다.
  select array_agg(b order by b) into v_blocks
  from generate_series(v_day + v_ch.start_t, v_day + v_ch.end_t - interval '1 minute', interval '2 hours') b
  where (b + interval '2 hours') at time zone v_tz > v_target;
  if v_blocks is null then
    v_day := core.next_call_day(v_day + 1, v_pol.call_hours, v_country);
    if v_day is null then
      return;
    end if;
    select array_agg(b order by b) into v_blocks
    from generate_series(v_day + v_ch.start_t, v_day + v_ch.end_t - interval '1 minute', interval '2 hours') b;
  end if;
  v_i := cardinality(v_blocks);
  v_pick := case when v_i <= 3 then array(select generate_series(1, v_i))
                 else array[1, (v_i + 1) / 2, v_i] end;
  for v_i in select unnest(v_pick) loop
    v_rank := v_rank + 1;
    return query
      select v_rank, 'policy_default'::text, 'call'::text,
             greatest(v_target, v_blocks[v_i] at time zone v_tz),
             least(v_blocks[v_i] + interval '2 hours', v_day + v_ch.end_t) at time zone v_tz,
             '{}'::text[], null::double precision;
  end loop;
end $$;

-- p_from 날짜부터 14일 안에서 공휴일이 아닌 첫 통화일. 없으면 null.
create or replace function core.next_call_day(p_from date, p_call_hours jsonb, p_country text) returns date
language sql stable as $$
  select d::date
  from generate_series(p_from, p_from + 13, interval '1 day') d
  where extract(isodow from d)::int = any ((core.call_hours(p_call_hours)).days)
    and not exists (select 1 from platform.holiday h where h.country = p_country and h.day = d::date)
  order by d
  limit 1
$$;

-- 오늘의 통화 목록. 단은 고정이고, 3단의 정렬만 예측 영역(기대값)이 바꾼다.
--   1  확정된 재통화 중 시각이 됐거나 지난 것    확정 시각 순
--   2  첫 통화 전이고 접수 뒤 기한(settings.worklist.new_lead_sla, 기본 5분) 안인 새 문의   접수 시각 순
--   3  나머지 진행 중인 문의                       priority_score 높은 순(기대값이 들어올 자리)
-- 시각이 아직 안 된 확정 재통화가 있는 문의는 목록에 넣지 않는다(그 시각에 1단으로 올라온다). 연락 거부 연락처는 뺀다.
-- 영업사원 화면의 조회이므로 담당자 조건을 반드시 건다(색인 lead_rep_worklist, db/bench의 계획 검사).
create or replace function core.rep_worklist(p_membership_id uuid default null, p_now timestamptz default now())
returns table (seq bigint, tier smallint, lead_id uuid, follow_up_id uuid, due_at timestamptz, priority real)
language sql stable as $$
  with
  me as (
    select app.tenant_id() as tenant_id, coalesce(p_membership_id, app.membership_id()) as membership_id,
           coalesce((t.settings #>> '{worklist,new_lead_sla}')::interval, interval '5 minutes') as sla
    from platform.tenant t where t.id = app.tenant_id()
  ),
  open_leads as (
    select l.id, l.status, l.received_at, l.first_call_at, l.priority_score, l.next_action_at
    from core.lead l
    join me on l.tenant_id = me.tenant_id and l.assigned_membership_id = me.membership_id
    join core.contact c on c.tenant_id = l.tenant_id and c.id = l.contact_id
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
  items as (
    select 1::smallint as tier, d.lead_id, d.id as follow_up_id, d.scheduled_at as due_at, o.priority_score as priority,
           d.scheduled_at as k1, null::real as k2, o.received_at as k3
    from due d join open_leads o on o.id = d.lead_id
    union all
    select 2, o.id, null, o.received_at + me.sla, o.priority_score, o.received_at, null, o.received_at
    from open_leads o cross join me
    where o.status = 'assigned' and o.first_call_at is null and o.received_at >= p_now - me.sla
      and not exists (select 1 from due d where d.lead_id = o.id)
    union all
    select 3, o.id, null, o.next_action_at, o.priority_score, null, o.priority_score, o.received_at
    from open_leads o cross join me
    where not exists (select 1 from sched s where s.lead_id = o.id)
      and not (o.status = 'assigned' and o.first_call_at is null and o.received_at >= p_now - me.sla)
  )
  select row_number() over (order by tier, k1 nulls last, k2 desc nulls last, k3, lead_id) as seq,
         tier, lead_id, follow_up_id, due_at, priority
  from items
  order by seq
$$;

reset role;
