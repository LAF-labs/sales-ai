-- 050_jobs.sql
-- 작업 큐: 고객사는 컨텍스트에서 정해지고, 디스패처는 함수로만 다루며, 공정하게 집고, 같은 대상은 겹쳐 돌지 않는다.

\set ON_ERROR_STOP on
\ir lib/context.psql

insert into platform.tenant (id, slug, name, status) values
  ('f1000000-0000-0000-0000-000000000001', 'tenant-jobs-1', '큐 시험 1', 'active'),
  ('f1000000-0000-0000-0000-000000000002', 'tenant-jobs-2', '큐 시험 2', 'active');

-- 1. 응용은 자기 고객사의 일만 넣는다. 컨텍스트가 없으면 넣을 수 없다.
set role t_api;
do $$
begin
  begin
    perform app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c001');
    raise exception '컨텍스트 없이 일을 넣음';
  exception when insufficient_privilege then null;
  end;
end $$;
begin;
select pg_temp.enter('f1000000-0000-0000-0000-000000000001', null, 'system');
select app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c001');
select app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c001');   -- 같은 일: 하나로 합친다
select app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c002');
select app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c003');
commit;
begin;
select pg_temp.enter('f1000000-0000-0000-0000-000000000002', null, 'system');
select app.enqueue_job('call.process', 'call', 'f1000000-0000-0000-0000-00000000c101');
commit;
do $$
begin
  begin
    perform count(*) from platform.job;
    raise exception '응용이 작업 큐를 직접 읽음';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

do $$
begin
  if (select count(*) from platform.job where tenant_id = 'f1000000-0000-0000-0000-000000000001') <> 3 then
    raise exception '같은 일이 합쳐지지 않음';
  end if;
  if (select count(*) from platform.job where tenant_id = 'f1000000-0000-0000-0000-000000000002') <> 1 then
    raise exception '다른 고객사의 일이 섞임';
  end if;
end $$;
update platform.job set created_at = now() - interval '1 minute';

-- 2. 디스패처는 테이블을 못 읽고 함수로만 집는다. 두 개를 집으면 고객사마다 하나씩.
set role t_dispatch;
do $$
declare
  n int;
begin
  begin
    perform count(*) from platform.job;
    raise exception '디스패처가 작업 큐를 직접 읽음';
  exception when insufficient_privilege then null;
  end;
  begin
    perform count(*) from core.call;
    raise exception '디스패처가 업무 데이터를 읽음';
  exception when insufficient_privilege then null;
  end;
  select count(distinct tenant_id) into n from platform.claim_jobs(array['call.process'], 2, 'w1');
  if n <> 2 then raise exception '공정하게 집지 않음: 고객사 %곳', n; end if;
end $$;
reset role;

-- 3. 실행 중인 대상에 새 일이 오면 하나가 더 대기하지만, 앞의 것이 끝나기 전에는 집히지 않는다.
do $$
declare
  v_running uuid;
begin
  select subject_id into v_running from platform.job
  where tenant_id = 'f1000000-0000-0000-0000-000000000001' and status = 'running';
  perform set_config('test.running', v_running::text, false);
end $$;
set role t_api;
begin;
select pg_temp.enter('f1000000-0000-0000-0000-000000000001', null, 'system');
select app.enqueue_job('call.process', 'call', current_setting('test.running')::uuid);
commit;
reset role;
set role t_dispatch;
do $$
declare
  r record;
  n int := 0;
begin
  for r in select * from platform.claim_jobs(array['call.process'], 10, 'w2') loop
    n := n + 1;
    if r.subject_id = current_setting('test.running')::uuid then
      raise exception '실행 중인 대상을 또 집음';
    end if;
  end loop;
  if n <> 2 then raise exception '남은 일 두 개를 집어야 함: %', n; end if;
end $$;
reset role;

-- 4. 끝내기와 실패: 다른 워커는 끝낼 수 없다. 새 일이 대기 중이면 합치고, 아니면 백오프로 다시, 시도를 다 쓰면 죽은 작업.
do $$
begin
  perform set_config('test.dup', (select id::text from platform.job
                                  where worker = 'w1' and status = 'running'
                                    and subject_id = current_setting('test.running')::uuid), false);
  perform set_config('test.job', (select id::text from platform.job
                                  where worker = 'w1' and status = 'running'
                                    and subject_id <> current_setting('test.running')::uuid), false);
end $$;
set role t_dispatch;
do $$
declare
  v_job uuid;
  v_status text;
begin
  select job_id into v_job from platform.claim_jobs(array['none.kind'], 1, 'w9') limit 1;   -- 없는 종류: 0행
  if v_job is not null then raise exception '없는 종류를 집음'; end if;
  if platform.finish_job(current_setting('test.job')::uuid, 'w-other') then
    raise exception '다른 워커가 끝냄';
  end if;
  v_status := platform.fail_job(current_setting('test.dup')::uuid, 'w1', 'stt.timeout', true);
  if v_status <> 'merged' then raise exception '대기 중인 새 일과 합치지 않음: %', v_status; end if;
  v_status := platform.fail_job(current_setting('test.job')::uuid, 'w1', 'stt.timeout', true);
  if v_status <> 'queued' then raise exception '다시 할 수 있는 실패가 대기열로 가지 않음: %', v_status; end if;
  begin
    perform platform.fail_job(current_setting('test.job')::uuid, 'w1', 'raw text with spaces', true);
  exception when check_violation then null;
  end;
end $$;
reset role;
do $$
begin
  if (select status from platform.job where id = current_setting('test.dup')::uuid) <> 'cancelled' then
    raise exception '합친 일이 닫히지 않음';
  end if;
  if (select run_after from platform.job where id = current_setting('test.job')::uuid) <= now() then
    raise exception '백오프가 없음';
  end if;
  begin
    update platform.job set last_error = '고객 이름이 들어간 오류' where id = current_setting('test.job')::uuid;
    raise exception '오류 칸에 본문이 들어감';
  exception when check_violation then null;
  end;
end $$;
-- 시도를 다 쓰게 만든 뒤 실패시키면 죽은 작업
update platform.job set status = 'running', worker = 'w1', lease_until = now() + interval '1 minute',
                        attempts = 6, run_after = now()
where id = current_setting('test.job')::uuid;
set role t_dispatch;
select platform.fail_job(current_setting('test.job')::uuid, 'w1', 'stt.timeout', true);
reset role;
do $$
begin
  if (select status from platform.job where id = current_setting('test.job')::uuid) <> 'dead' then
    raise exception '시도를 다 쓴 일이 죽은 작업이 아님';
  end if;
end $$;

-- 5. 임대가 끝난 실행 중 작업은 다른 워커가 다시 집는다.
do $$
declare
  v_job uuid;
begin
  select id into v_job from platform.job where status = 'running' and worker = 'w2' order by id limit 1;
  update platform.job set lease_until = now() - interval '1 second' where id = v_job;
  perform set_config('test.expired', v_job::text, false);
end $$;
set role t_dispatch;
do $$
begin
  if not exists (select 1 from platform.claim_jobs(array['call.process'], 10, 'w3') c
                 where c.job_id = current_setting('test.expired')::uuid and c.attempt = 2) then
    raise exception '임대가 끝난 작업을 다시 집지 않음';
  end if;
  if platform.finish_job(current_setting('test.expired')::uuid, 'w2') then
    raise exception '임대를 잃은 워커가 끝냄';
  end if;
  if not platform.finish_job(current_setting('test.expired')::uuid, 'w3') then
    raise exception '새 워커가 끝내지 못함';
  end if;
end $$;
reset role;

-- 6. 카드 사실 수정 트리거가 큐로 간다(030에서 확인). 큐 행에는 내용 칸이 없다.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'platform' and table_name = 'job' and data_type in ('jsonb', 'json', 'bytea')) then
    raise exception '작업 큐에 내용을 담을 칸이 있음';
  end if;
end $$;
