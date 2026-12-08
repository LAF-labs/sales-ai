// 관문을 통과한 SQL을 분석 역할의 읽기 전용 거래에서 실행한다.
// 확장 프로토콜의 문장 하나(서버가 여러 문장을 거부), 시간 제한, 행 상한, 결과 크기 상한을 건다.

import type { Database, TenantContext } from '@sales-ai/db';
import { checkQuery, type GateOptions, type Rejection } from './gate.ts';

export interface RunOptions extends GateOptions {
  readonly maxRows?: number;
  readonly maxBytes?: number;
  readonly statementTimeoutMs?: number;
  readonly lockTimeoutMs?: number;
}

export type RunResult =
  | {
      readonly ok: true;
      readonly sql: string;
      readonly rows: readonly Record<string, unknown>[];
      readonly truncated: boolean;
    }
  | { readonly ok: false; readonly reasons: readonly Rejection[] };

export async function runAnalyticsQuery(
  db: Database,
  ctx: TenantContext,
  sql: string,
  opts: RunOptions = {},
): Promise<RunResult> {
  const gate = await checkQuery(sql, opts);
  if (!gate.ok) return gate;
  const maxRows = opts.maxRows ?? 500;
  const maxBytes = opts.maxBytes ?? 512 * 1024;
  const limits = { statementTimeoutMs: opts.statementTimeoutMs ?? 5_000, lockTimeoutMs: opts.lockTimeoutMs ?? 1_000 };

  const result = await db.withAnalytics(ctx, limits, (tx) => tx.query(gate.wrapped, [maxRows + 1]));
  let rows = result.rows.slice(0, maxRows);
  let truncated = result.rows.length > maxRows;
  // 결과 크기 상한: 앞에서부터 넘지 않는 데까지만 돌려준다.
  let bytes = 0;
  for (let i = 0; i < rows.length; i++) {
    bytes += Buffer.byteLength(JSON.stringify(rows[i]), 'utf8');
    if (bytes > maxBytes) {
      rows = rows.slice(0, i);
      truncated = true;
      break;
    }
  }
  return { ok: true, sql: gate.sql, rows, truncated };
}
