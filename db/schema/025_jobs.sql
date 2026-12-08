-- 025_jobs.sql
-- 작업 큐. 고객사를 가로질러 일감을 집되 내용은 보지 않는다(docs/design/08 1.1).
--   - 행에는 종류, 대상 종류와 id, 실행 시각, 시도 횟수, 임대 만료만 있다. 전사, 이름 같은 내용은 없다.
--   - 응용(app_rw)은 서명된 컨텍스트 안에서 app.enqueue_job()으로만 넣는다. 고객사는 컨텍스트에서 정해진다.
--   - 디스패처(app_dispatch)는 claim/finish/fail 함수만 실행한다. 집은 뒤 그 고객사로 시스템 컨텍스트를 걸어 일한다.

set role app_owner;

create table platform.job_kind (
  key           text primary key check (key ~ '^[a-z][a-z0-9_]*(\.[a-z][a-z0-9_]*)+$'),
  description   text not null,
  max_attempts  int not null default 5 check (max_attempts between 1 and 50),
  backoff       interval not null default interval '30 seconds',   -- n번째 실패 뒤 backoff × 2^(n-1), 최대 1시간
  lease         interval not null default interval '5 minutes',
  priority      int not null default 100                          -- 작을수록 먼저
);

create table platform.job (
  id            uuid primary key default app.uuid_v7(),
  tenant_id     uuid not null references platform.tenant (id),
  kind          text not null references platform.job_kind (key),
  subject_type  text not null check (subject_type in ('call', 'lead', 'contact', 'tenant')),
  subject_id    uuid not null,
  status        text not null default 'queued' check (status in ('queued', 'running', 'done', 'dead', 'cancelled')),
  run_after     timestamptz not null default now(),
  attempts      int not null default 0,
  lease_until   timestamptz,
  worker        text check (worker ~ '^[A-Za-z0-9_.:-]{1,64}$'),
  -- 오류는 코드만 남긴다. 본문(전사, 응답)이 들어갈 자리가 없다.
  last_error    text check (last_error ~ '^[a-z0-9_.:-]{1,80}$'),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  finished_at   timestamptz,
  check (status <> 'running' or lease_until is not null)
);
-- 같은 대상의 같은 일은 대기 중에 하나만. 실행 중인 것 뒤에 하나가 더 대기할 수 있다(그 사이 바뀐 입력을 놓치지 않는다).
create unique index job_queued_once on platform.job (tenant_id, kind, subject_id) where status = 'queued';
create index job_ready on platform.job (run_after) where status = 'queued';
create index job_leased on platform.job (lease_until) where status = 'running';

-- 넣기의 본체. 고객사를 인자로 받으므로 응용 역할에는 열지 않는다. 행 트리거처럼
-- 이미 RLS를 통과한 행의 tenant_id를 아는 소유자 권한 코드만 부른다.
create or replace function platform.enqueue_job_for(p_tenant uuid, p_kind text, p_subject_type text, p_subject_id uuid,
                                                    p_run_after timestamptz)
returns uuid
language plpgsql security definer set search_path = pg_catalog, platform as $$
declare
  v_id uuid;
begin
  insert into platform.job (tenant_id, kind, subject_type, subject_id, run_after)
  values (p_tenant, p_kind, p_subject_type, p_subject_id, coalesce(p_run_after, now()))
  on conflict (tenant_id, kind, subject_id) where status = 'queued'
  do update set run_after = least(platform.job.run_after, excluded.run_after), updated_at = now()
  returning id into v_id;
  return v_id;
end $$;

-- 응용이 일감을 넣는다. 고객사는 서명된 컨텍스트에서 오므로 다른 고객사의 일을 넣을 수 없다.
-- 이미 대기 중이면 실행 시각만 앞당긴다.
create or replace function app.enqueue_job(p_kind text, p_subject_type text, p_subject_id uuid,
                                           p_run_after timestamptz default now())
returns uuid
language plpgsql security definer set search_path = pg_catalog, app, platform as $$
declare
  v_tenant uuid := app.tenant_id();
begin
  if v_tenant is null then
    raise exception 'tenant context is not set' using errcode = '42501';
  end if;
  return platform.enqueue_job_for(v_tenant, p_kind, p_subject_type, p_subject_id, p_run_after);
end $$;

-- 디스패처가 일감을 집는다. 고객사마다 가장 앞의 것부터 돌아가며 집어 큰 고객사가 작은 고객사를 굶기지 않는다.
-- 같은 대상의 같은 일이 실행 중이면 건너뛴다. 임대가 끝난 실행 중 작업은 다시 집힌다(워커가 죽어도 멈추지 않는다).
create or replace function platform.claim_jobs(p_kinds text[], p_limit int, p_worker text)
returns table (job_id uuid, tenant_id uuid, kind text, subject_type text, subject_id uuid, attempt int)
language plpgsql security definer set search_path = pg_catalog, platform as $$
begin
  if p_limit is null or p_limit < 1 or p_limit > 100 then
    raise exception 'limit must be 1..100';
  end if;
  -- 시도를 다 쓴 채 임대가 끝난 작업은 죽은 작업으로 돌린다.
  update platform.job j set status = 'dead', finished_at = now(), updated_at = now(),
         last_error = coalesce(j.last_error, 'lease_expired')
  from platform.job_kind k
  where k.key = j.kind and j.status = 'running' and j.lease_until < now() and j.attempts >= k.max_attempts;

  return query
  with ready as (
    select j.id, k.priority, j.run_after,
           row_number() over (partition by j.tenant_id order by k.priority, j.run_after, j.id) as turn
    from platform.job j
    join platform.job_kind k on k.key = j.kind
    where j.kind = any (p_kinds)
      and ((j.status = 'queued' and j.run_after <= now()) or (j.status = 'running' and j.lease_until < now()))
      and not exists (
        select 1 from platform.job r
        where r.tenant_id = j.tenant_id and r.kind = j.kind and r.subject_id = j.subject_id
          and r.status = 'running' and r.lease_until >= now() and r.id <> j.id)
  ),
  picked as (
    select r.id from ready r order by r.turn, r.priority, r.run_after, r.id limit p_limit
  ),
  locked as (
    select j.id from platform.job j
    where j.id in (select p.id from picked p)
      and ((j.status = 'queued' and j.run_after <= now()) or (j.status = 'running' and j.lease_until < now()))
    for update skip locked
  )
  update platform.job j
     set status = 'running', attempts = j.attempts + 1, lease_until = now() + k.lease,
         worker = p_worker, updated_at = now()
  from platform.job_kind k, locked l
  where j.id = l.id and k.key = j.kind
  returning j.id, j.tenant_id, j.kind, j.subject_type, j.subject_id, j.attempts;
end $$;

-- 끝난 일. 이 워커가 집은 실행 중인 일만 끝낼 수 있다(임대가 끝나 다른 워커가 집었으면 false).
create or replace function platform.finish_job(p_job_id uuid, p_worker text)
returns boolean
language plpgsql security definer set search_path = pg_catalog, platform as $$
begin
  update platform.job set status = 'done', finished_at = now(), updated_at = now(), lease_until = null
  where id = p_job_id and worker = p_worker and status = 'running';
  return found;
end $$;

-- 실패한 일. 다시 할 수 있으면 지수 백오프로 대기열에 돌려놓고, 시도를 다 쓰면 죽은 작업으로 둔다.
-- 그사이 같은 대상의 새 일이 대기 중이면 그 일이 최신 입력으로 다시 하므로 이 일은 합친다('cancelled').
create or replace function platform.fail_job(p_job_id uuid, p_worker text, p_error text, p_retryable boolean)
returns text
language plpgsql security definer set search_path = pg_catalog, platform as $$
declare
  v_status text;
begin
  if p_retryable then
    update platform.job j
       set status = 'cancelled', finished_at = now(), last_error = p_error, lease_until = null, updated_at = now()
    where j.id = p_job_id and j.worker = p_worker and j.status = 'running'
      and exists (select 1 from platform.job q
                  where q.tenant_id = j.tenant_id and q.kind = j.kind and q.subject_id = j.subject_id
                    and q.status = 'queued')
    returning j.status into v_status;
    if found then
      return 'merged';
    end if;
  end if;
  update platform.job j
     set status = case when p_retryable and j.attempts < k.max_attempts then 'queued' else 'dead' end,
         run_after = case when p_retryable and j.attempts < k.max_attempts
                          then now() + least(k.backoff * power(2, j.attempts - 1), interval '1 hour')
                          else j.run_after end,
         finished_at = case when p_retryable and j.attempts < k.max_attempts then null else now() end,
         last_error = p_error, lease_until = null, updated_at = now()
  from platform.job_kind k
  where k.key = j.kind and j.id = p_job_id and j.worker = p_worker and j.status = 'running'
  returning j.status into v_status;
  return v_status;
end $$;

-- 끝난 작업을 정리한다(운영 콘솔의 야간 작업).
create or replace function platform.purge_jobs(p_older_than interval default interval '7 days')
returns int
language sql security definer set search_path = pg_catalog, platform as $$
  with d as (
    delete from platform.job where status in ('done', 'cancelled') and finished_at < now() - p_older_than returning 1
  ) select count(*)::int from d
$$;

insert into platform.job_kind (key, description, max_attempts, backoff, lease, priority) values
  ('call.process',            '통화 한 건의 파이프라인(관문 A부터 계획까지)',      6, '30 seconds', '10 minutes', 50),
  ('points.generate',         '짚을 포인트 실시간 생성(다음 통화가 오늘)',         4, '1 minute',   '5 minutes',  60),
  ('points.batch_submit',     '짚을 포인트 배치 제출(다음 통화가 내일 이후)',      4, '5 minutes',  '10 minutes', 120),
  ('points.batch_collect',    '제출한 배치의 결과 받기',                           20, '10 minutes', '10 minutes', 120),
  ('customer_card.rebuild',   '고객 카드 다시 만들기',                             5, '10 seconds', '2 minutes',  80),
  ('prompt_block.refresh',    '고객사 프롬프트 블록을 정해진 시각에 다시 만들기',  5, '5 minutes',  '5 minutes',  150),
  ('stats.nightly',           '관계 통계, 연결률, 개념 상태의 밤 스냅숏',          5, '10 minutes', '30 minutes', 200),
  ('ad_feedback.send',        '광고 매체에 문의 단계 사건 보내기',                 8, '10 minutes', '5 minutes',  150);

reset role;

revoke all on platform.job, platform.job_kind from public;
revoke execute on function app.enqueue_job(text, text, uuid, timestamptz) from public;
revoke execute on function platform.enqueue_job_for(uuid, text, text, uuid, timestamptz) from public;
grant execute on function app.enqueue_job(text, text, uuid, timestamptz) to app_rw;
revoke execute on function platform.claim_jobs(text[], int, text), platform.finish_job(uuid, text),
                           platform.fail_job(uuid, text, text, boolean), platform.purge_jobs(interval) from public;
grant usage on schema platform to app_dispatch;
grant execute on function platform.claim_jobs(text[], int, text), platform.finish_job(uuid, text),
                          platform.fail_job(uuid, text, text, boolean) to app_dispatch;
grant execute on function platform.purge_jobs(interval) to app_platform;
grant select on platform.job, platform.job_kind to app_platform;
