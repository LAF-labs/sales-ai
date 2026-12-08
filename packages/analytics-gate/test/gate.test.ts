import { test } from 'node:test';
import assert from 'node:assert/strict';
import { checkQuery, type RejectCode } from '../src/index.ts';

async function accepts(sql: string): Promise<string> {
  const r = await checkQuery(sql);
  assert.ok(r.ok, `거부됨: ${sql}\n${JSON.stringify(r.ok ? null : r.reasons)}`);
  return r.wrapped;
}

async function rejects(sql: string, code: RejectCode): Promise<void> {
  const r = await checkQuery(sql);
  assert.equal(r.ok, false, `통과됨: ${sql}`);
  if (!r.ok) assert.ok(r.reasons.some((x) => x.code === code), `${sql}\n기대 ${code}, 실제 ${JSON.stringify(r.reasons)}`);
}

test('평범한 분석 질의는 통과하고 행 상한으로 감싸진다', async () => {
  const w = await accepts(`
    with by_source as (
      select source_kind, count(*) as n, count(*) filter (where is_won) as won
      from analytics.lead_facts
      where received_at >= now() - interval '30 days'
      group by 1
    )
    select source_kind, n, round(won::numeric / nullif(n, 0), 3) as rate,
           rank() over (order by n desc) as r
    from by_source order by n desc;`);
  assert.match(w, /^select \* from \(\n[\s\S]*\n\) as q limit \$1$/);
  assert.ok(!w.includes(';'), '끝의 세미콜론은 빠져야 한다');
});

test('조인, 하위 질의, 날짜 함수, 형 변환, 생성 함수', async () => {
  await accepts(`select date_trunc('week', c.started_at at time zone 'Asia/Seoul')::date as wk,
                        extract(dow from c.started_at) as dow, avg(c.talk_seconds)::int as avg_talk,
                        sum(case when c.connected then 1 else 0 end) as connected
                 from analytics.call_facts c
                 join analytics.lead_facts l on l.lead_id = c.lead_id
                 where exists (select 1 from analytics.call_concepts k where k.call_id = c.call_id and k.concept_key = 'price')
                   and l.status in ('won', 'lost') and coalesce(c.round_no, 0) between 1 and 3
                 group by 1, 2`);
  await accepts(`select d::date, count(l.lead_id) from generate_series(date '2026-11-01', date '2026-11-30', interval '1 day') d
                 left join analytics.lead_facts l on l.received_at::date = d::date group by 1 order by 1`);
  await accepts(`select percentile_cont(0.5) within group (order by first_call_delay_sec) from analytics.lead_facts`);
});

test('문장이 둘이거나 SELECT가 아니면 거부', async () => {
  await rejects(`select 1; select 2`, 'not_single_select');
  await rejects(`set app.ctx = 'x'`, 'not_single_select');
  await rejects(`reset app.ctx`, 'not_single_select');
  await rejects(`delete from analytics.lead_facts`, 'not_single_select');
  await rejects(`do $$ begin perform 1; end $$`, 'not_single_select');
  await rejects(`select 1 from analytics.lead_facts where`, 'syntax_error');
});

test('분석 뷰가 아닌 테이블과 시스템 카탈로그는 거부', async () => {
  await rejects(`select * from core.lead`, 'relation_not_allowed');
  await rejects(`select * from pg_catalog.pg_authid`, 'relation_not_allowed');
  await rejects(`select * from pg_user`, 'relation_not_allowed');
  await rejects(`select * from lead_facts`, 'relation_not_allowed');
  await rejects(`select * from app.context_key`, 'relation_not_allowed');
  await rejects(`select * from sales.analytics.lead_facts`, 'relation_not_allowed');
});

test('CTE 이름의 보이는 범위는 PostgreSQL 규칙을 따른다', async () => {
  // 앞 CTE는 뒤 CTE를 못 본다. 뒤 이름은 검색 경로의 진짜 테이블로 풀리므로 막아야 한다.
  await rejects(`with a as (select * from pg_settings), pg_settings as (select 1) select * from a`, 'relation_not_allowed');
  await rejects(`with a as (select * from b), b as (select 1 as x) select * from a`, 'relation_not_allowed');
  await accepts(`with b as (select 1 as x), a as (select * from b) select * from a`);
  // 바깥 CTE는 하위 질의 안에서 보인다.
  await accepts(`with b as (select 1 as x) select (select max(x) from b), * from (select * from b) s`);
  await rejects(`with recursive r(n) as (select 1 union all select n + 1 from r) select * from r`, 'recursive_cte');
  await rejects(`with d as (delete from analytics.lead_facts returning *) select * from d`, 'not_single_select');
});

test('위험한 함수, 형, 연산자, 절은 거부', async () => {
  await rejects(`select pg_sleep(10)`, 'function_not_allowed');
  await rejects(`select set_config('app.ctx', 'x', true)`, 'function_not_allowed');
  await rejects(`select current_setting('app.ctx')`, 'function_not_allowed');
  await rejects(`select query_to_xml('set app.ctx = 1', true, true, '')`, 'function_not_allowed');
  await rejects(`select public.count(*) from analytics.lead_facts`, 'function_not_allowed');
  await rejects(`select * from pg_ls_dir('.')`, 'function_not_allowed');
  await rejects(`select 'pg_authid'::regclass`, 'type_not_allowed');
  await rejects(`select '{1}'::int[]`, 'type_not_allowed');
  await rejects(`select current_user`, 'function_not_allowed');
  await rejects(`select 1 where 'a' ~ 'a'`, 'operator_not_allowed');
  await rejects(`select operator(pg_catalog.+)(1, 2)`, 'operator_not_allowed');
  await rejects(`select 1 where 'a' similar to 'a'`, 'operator_not_allowed');
  await rejects(`select * from analytics.lead_facts for update`, 'locking_clause');
  await rejects(`select * into t from analytics.lead_facts`, 'select_into');
  await rejects(`select $1`, 'parameter_not_allowed');
  await rejects(`select 'a' collate "C"`, 'node_not_allowed');
  await rejects(`select * from analytics.lead_facts tablesample system (10)`, 'node_not_allowed');
});

test('괄호로 감싼 질의를 빠져나가려는 시도는 거부', async () => {
  await rejects(`select 1) as q; select * from pg_authid; select (1`, 'syntax_error');
  await rejects(`select 1 -- \n) as q limit 1000000; --`, 'syntax_error');
  await rejects(`select 1 /*`, 'syntax_error');
  const w = await accepts(`select 1 as x -- 끝의 주석`);
  assert.ok(w.endsWith('\n) as q limit $1'), '줄 주석이 바깥 괄호를 먹지 않아야 한다');
});

test('집합 연산의 두 가지도 같은 규칙으로 검사한다', async () => {
  await accepts(`select source_kind from analytics.lead_facts union all select 'none'`);
  await accepts(`(with a as (select 1 as x) select x from a) union all select 2`);
  await rejects(`select 1 as x union all select oid::int from pg_class`, 'relation_not_allowed');
  await rejects(`select 1 as x union (select 1 from analytics.lead_facts for update)`, 'locking_clause');
  await rejects(`select 1 as x except select pg_sleep(1)::int`, 'function_not_allowed');
  await rejects(`(with recursive r(n) as (select 1 union all select n + 1 from r) select n from r) union select 1`, 'recursive_cte');
});

test('허용 목록의 뷰 이름을 주면 그 밖은 거부', async () => {
  const relations = new Set(['lead_facts']);
  assert.equal((await checkQuery('select * from analytics.lead_facts', { relations })).ok, true);
  const r = await checkQuery('select * from analytics.call_facts', { relations });
  assert.equal(r.ok, false);
});

test('너무 긴 질의는 거부', async () => {
  await rejects(`select ${'1 + '.repeat(10_000)}1`, 'too_long');
});
