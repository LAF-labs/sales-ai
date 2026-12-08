// 통합 시험 전용 도우미. 운영 코드에서 import하지 않는다(scripts/check-deps.mjs가 검사).
// db/tests/with_db.sh가 넘긴 환경 변수를 읽어 DB와 슈퍼유저 연결을 만든다.

import pg from 'pg';
import { Database } from './database.ts';
import type { ContextKey, TenantContext } from './context.ts';

export interface TestEnv {
  readonly dbUrl: string;
  readonly analyticsUrl: string;
  readonly dispatchUrl: string;
  readonly platformUrl: string;
  readonly adminUrl: string;
  readonly key: ContextKey;
}

// with_db.sh 밖에서 부르면 null. 시험은 이때 건너뛴다.
export function testEnv(): TestEnv | null {
  const { SALES_AI_TEST_DB_URL, SALES_AI_TEST_ANALYTICS_URL, SALES_AI_TEST_DISPATCH_URL, SALES_AI_TEST_PLATFORM_URL, SALES_AI_TEST_ADMIN_URL, SALES_AI_TEST_CTX_KEY } =
    process.env;
  if (!SALES_AI_TEST_DB_URL || !SALES_AI_TEST_ANALYTICS_URL || !SALES_AI_TEST_DISPATCH_URL || !SALES_AI_TEST_PLATFORM_URL || !SALES_AI_TEST_ADMIN_URL || !SALES_AI_TEST_CTX_KEY) {
    return null;
  }
  const [id, hex] = SALES_AI_TEST_CTX_KEY.split(':');
  return {
    dbUrl: SALES_AI_TEST_DB_URL,
    analyticsUrl: SALES_AI_TEST_ANALYTICS_URL,
    dispatchUrl: SALES_AI_TEST_DISPATCH_URL,
    platformUrl: SALES_AI_TEST_PLATFORM_URL,
    adminUrl: SALES_AI_TEST_ADMIN_URL,
    key: { id: Number(id), secret: Buffer.from(hex ?? '', 'hex') },
  };
}

export function testDatabase(env: TestEnv, key: ContextKey = env.key): Database {
  return new Database({ connectionString: env.dbUrl, analyticsConnectionString: env.analyticsUrl, key, maxConnections: 2 });
}

// 슈퍼유저로 시험 자료를 넣는다. RLS를 지나므로 시험 준비에만 쓴다.
export async function adminExec(env: TestEnv, sql: string, values: readonly unknown[] = []): Promise<void> {
  const client = new pg.Client({ connectionString: env.adminUrl });
  await client.connect();
  try {
    await client.query(sql, [...values]);
  } finally {
    await client.end();
  }
}

// 슈퍼유저로 읽는다. 시험의 확인(저장된 값, 모델 호출 기록)에만 쓴다.
export async function adminQuery<R extends Record<string, unknown>>(env: TestEnv, sql: string, values: readonly unknown[] = []): Promise<R[]> {
  const client = new pg.Client({ connectionString: env.adminUrl });
  await client.connect();
  try {
    return (await client.query<R>(sql, [...values])).rows;
  } finally {
    await client.end();
  }
}

// ── 지어낸 시험 자료: 고객사 둘(A, B)에 관리자 한 명과 문의 몇 건씩 ──

export const A = 'a1000000-0000-4000-8000-000000000001';
export const B = 'b1000000-0000-4000-8000-000000000001';
export const A_ADMIN = 'a1000000-0000-4000-8000-0000000000a1';
export const B_ADMIN = 'b1000000-0000-4000-8000-0000000000a1';

export const ctxA: TenantContext = { tenantId: A, membershipId: A_ADMIN, role: 'admin' };
export const ctxB: TenantContext = { tenantId: B, membershipId: B_ADMIN, role: 'admin' };

// 고객사마다 문의 n건. 고객사 A는 3건, B는 2건.
export const SEED = `
insert into platform.tenant (id, slug, name, status) values
  ('${A}', 'it-tenant-a', '시험 A사', 'active'),
  ('${B}', 'it-tenant-b', '시험 B사', 'active')
on conflict do nothing;
insert into platform.user_account (id, auth_subject, display_name) values
  ('a1000000-0000-4000-8000-0000000000f1', 'it-sub-a', 'A 관리자'),
  ('b1000000-0000-4000-8000-0000000000f1', 'it-sub-b', 'B 관리자')
on conflict do nothing;
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('${A}', '${A_ADMIN}', 'a1000000-0000-4000-8000-0000000000f1', 'admin', 'A 관리자'),
  ('${B}', '${B_ADMIN}', 'b1000000-0000-4000-8000-0000000000f1', 'admin', 'B 관리자')
on conflict do nothing;
insert into core.contact (tenant_id, id) values
  ('${A}', 'a1000000-0000-4000-8000-000000000c01'),
  ('${B}', 'b1000000-0000-4000-8000-000000000c01')
on conflict do nothing;
insert into core.lead (tenant_id, id, contact_id, received_at) values
  ('${A}', 'a1000000-0000-4000-8000-000000000101', 'a1000000-0000-4000-8000-000000000c01', '2026-11-01 09:00+09'),
  ('${A}', 'a1000000-0000-4000-8000-000000000102', 'a1000000-0000-4000-8000-000000000c01', '2026-11-02 09:00+09'),
  ('${A}', 'a1000000-0000-4000-8000-000000000103', 'a1000000-0000-4000-8000-000000000c01', '2026-11-03 09:00+09'),
  ('${B}', 'b1000000-0000-4000-8000-000000000101', 'b1000000-0000-4000-8000-000000000c01', '2026-11-01 09:00+09'),
  ('${B}', 'b1000000-0000-4000-8000-000000000102', 'b1000000-0000-4000-8000-000000000c01', '2026-11-02 09:00+09')
on conflict do nothing;
`;
