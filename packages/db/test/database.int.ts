// 실제 DB에 대고 DB 문(withTenant)을 시험한다. db/tests/with_db.sh 안에서만 돈다.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { A, A_ADMIN, B, SEED, adminExec, ctxA, ctxB, testDatabase, testEnv } from '../src/testing.ts';
import type { Database } from '../src/index.ts';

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

test('응용 서버의 서명을 DB가 받아들이고 컨텍스트를 읽는다', { skip }, async () => {
  const r = await db.withTenant(ctxA, (tx) =>
    tx.query<{ t: string; m: string; r: string }>('select app.tenant_id()::text as t, app.membership_id()::text as m, app.role() as r'),
  );
  assert.deepEqual(r.rows[0], { t: A, m: A_ADMIN, r: 'admin' });
});

test('거래마다 그 고객사의 행만 보인다(같은 연결을 이어 써도)', { skip }, async () => {
  for (let i = 0; i < 3; i++) {
    const a = await db.withTenant(ctxA, (tx) => tx.query<{ n: number }>('select count(*)::int as n from core.lead'));
    const b = await db.withTenant(ctxB, (tx) => tx.query<{ n: number }>('select count(*)::int as n from core.lead'));
    assert.equal(a.rows[0]?.n, 3);
    assert.equal(b.rows[0]?.n, 2);
  }
});

test('거래가 끝나면 컨텍스트가 남지 않는다', { skip }, async () => {
  await db.withTenant(ctxA, async () => undefined);
  // 같은 풀의 연결에서 컨텍스트를 B로 걸면 B만 본다. A의 값이 섞이지 않는다.
  const r = await db.withTenant(ctxB, (tx) => tx.query<{ t: string }>('select distinct tenant_id::text as t from core.lead'));
  assert.deepEqual(r.rows, [{ t: B }]);
});

test('다른 비밀 키로 서명하면 아무 행도 보이지 않고 쓰기도 막힌다', { skip }, async () => {
  if (env === null) return;
  const forged = testDatabase(env, { id: env.key.id, secret: Buffer.alloc(32, 7) });
  try {
    const r = await forged.withTenant(ctxA, (tx) => tx.query<{ n: number }>('select count(*)::int as n from core.lead'));
    assert.equal(r.rows[0]?.n, 0);
    await assert.rejects(
      forged.withTenant(ctxA, (tx) => tx.query(`insert into core.contact (tenant_id) values ($1)`, [A])),
      (e: { code?: string }) => e.code === '42501',
    );
  } finally {
    await forged.close();
  }
});

test('던지면 되돌린다', { skip }, async () => {
  await assert.rejects(
    db.withTenant(ctxA, async (tx) => {
      await tx.query(`insert into core.contact (tenant_id, id) values ($1, 'a1000000-0000-4000-8000-000000000c99')`, [A]);
      throw new Error('중단');
    }),
    /중단/,
  );
  const r = await db.withTenant(ctxA, (tx) =>
    tx.query<{ n: number }>(`select count(*)::int as n from core.contact where id = 'a1000000-0000-4000-8000-000000000c99'`),
  );
  assert.equal(r.rows[0]?.n, 0);
});

test('한 번에 여러 문장을 보낼 수 없다', { skip }, async () => {
  await assert.rejects(db.withTenant(ctxA, (tx) => tx.query(`select 1; reset app.ctx`)), (e: { code?: string }) => e.code === '42601');
});
