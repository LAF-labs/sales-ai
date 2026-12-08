// 관문과 분석 역할을 실제 DB에 대고 시험한다. db/tests/with_db.sh 안에서만 돈다.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED, adminExec, ctxA, ctxB, testDatabase, testEnv } from '@sales-ai/db/testing';
import type { Database } from '@sales-ai/db';
import { runAnalyticsQuery } from '../src/index.ts';

const env = testEnv();
const skip = env === null ? 'db/tests/with_db.sh 밖에서는 건너뜀' : false;
let db: Database;

before(async () => {
  if (env === null) return;
  await adminExec(env, SEED);
  db = testDatabase(env);
});
after(async () => {
  await db?.close();
});

test('분석 뷰에서 그 고객사의 행만 읽는다', { skip }, async () => {
  const sql = `select count(*)::int as n, min(received_at) as first from analytics.lead_facts`;
  const a = await runAnalyticsQuery(db, ctxA, sql);
  const b = await runAnalyticsQuery(db, ctxB, sql);
  assert.ok(a.ok && b.ok);
  assert.equal(a.rows[0]?.['n'], 3);
  assert.equal(b.rows[0]?.['n'], 2);
});

test('행 상한을 넘으면 잘라서 알린다', { skip }, async () => {
  const r = await runAnalyticsQuery(db, ctxA, `select lead_id from analytics.lead_facts order by received_at`, { maxRows: 2 });
  assert.ok(r.ok);
  assert.equal(r.rows.length, 2);
  assert.equal(r.truncated, true);
});

test('결과 크기 상한을 넘으면 잘라서 알린다', { skip }, async () => {
  const r = await runAnalyticsQuery(db, ctxA, `select lead_id, received_at from analytics.lead_facts`, { maxBytes: 120 });
  assert.ok(r.ok);
  assert.equal(r.truncated, true);
  assert.ok(r.rows.length < 3);
});

test('오래 걸리면 끊고 이유를 돌려준다', { skip }, async () => {
  const r = await runAnalyticsQuery(db, ctxA, `select count(*) from generate_series(1, 2000000000) g`, { statementTimeoutMs: 200 });
  assert.equal(r.ok, false);
  assert.ok(!r.ok && r.stage === 'execute' && r.code === 'timeout');
});

test('관문이 막는 질의는 DB에 가지 않는다', { skip }, async () => {
  const r = await runAnalyticsQuery(db, ctxA, `select * from core.lead`);
  assert.ok(!r.ok && r.stage === 'gate');
});

test('관문을 지나쳐도 분석 역할은 기본 테이블과 컨텍스트 함수에 닿지 못한다', { skip }, async () => {
  const limits = { statementTimeoutMs: 1_000, lockTimeoutMs: 500 };
  for (const sql of [
    'select count(*) from core.lead',
    'select count(*) from app.context_key',
    `select set_config('app.ctx', 'x', true)`,
  ]) {
    await assert.rejects(db.withAnalytics(ctxA, limits, (tx) => tx.query(sql)), (e: { code?: string }) => e.code === '42501', sql);
  }
  // 읽기 전용 거래: 임시 테이블도 만들 수 없다.
  await assert.rejects(
    db.withAnalytics(ctxA, limits, (tx) => tx.query(`create temp table t as select 1`)),
    (e: { code?: string }) => e.code === '25006',
  );
});
