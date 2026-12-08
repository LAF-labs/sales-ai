// 관문을 통과한 SQL을 분석 역할의 읽기 전용 거래에서 실행한다.
// 확장 프로토콜의 문장 하나(서버가 여러 문장을 거부), 시간 제한, 행 상한, 결과 크기 상한을 건다.
// 실패는 던지지 않고 이유를 돌려준다. AI 채팅이 이유를 보고 더 가벼운 질의로 다시 쓸 수 있게 한다.

import type { Database, TenantContext } from '@sales-ai/db';
import { checkQuery, type GateOptions, type Rejection } from './gate.ts';

export interface RunOptions extends GateOptions {
  readonly maxRows?: number;
  readonly maxBytes?: number;
  readonly statementTimeoutMs?: number;
  readonly lockTimeoutMs?: number;
}

export type ExecErrorCode = 'timeout' | 'permission_denied' | 'execution_error';

export type RunResult =
  | {
      readonly ok: true;
      readonly sql: string;
      readonly rows: readonly Record<string, unknown>[];
      readonly truncated: boolean;
    }
  | { readonly ok: false; readonly stage: 'gate'; readonly reasons: readonly Rejection[] }
  | { readonly ok: false; readonly stage: 'execute'; readonly code: ExecErrorCode; readonly sqlstate: string; readonly message: string };

// PostgreSQL 오류 코드 → 채팅에 돌려줄 분류
function classify(sqlstate: string): ExecErrorCode {
  if (sqlstate === '57014') return 'timeout'; // query_canceled (statement_timeout)
  if (sqlstate === '55P03') return 'timeout'; // lock_not_available (lock_timeout)
  if (sqlstate === '42501') return 'permission_denied';
  return 'execution_error';
}

function sqlstateOf(err: unknown): string | null {
  if (typeof err !== 'object' || err === null || !('code' in err)) return null;
  const code = (err as { code: unknown }).code;
  return typeof code === 'string' && /^[0-9A-Z]{5}$/.test(code) ? code : null;
}

export async function runAnalyticsQuery(
  db: Database,
  ctx: TenantContext,
  sql: string,
  opts: RunOptions = {},
): Promise<RunResult> {
  const gate = await checkQuery(sql, opts);
  if (!gate.ok) return { ok: false, stage: 'gate', reasons: gate.reasons };
  const maxRows = opts.maxRows ?? 500;
  const maxBytes = opts.maxBytes ?? 512 * 1024;
  const limits = { statementTimeoutMs: opts.statementTimeoutMs ?? 5_000, lockTimeoutMs: opts.lockTimeoutMs ?? 1_000 };

  let fetched: readonly Record<string, unknown>[];
  try {
    const result = await db.withAnalytics(ctx, limits, (tx) => tx.query(gate.wrapped, [maxRows + 1]));
    fetched = result.rows;
  } catch (err) {
    // DB 오류만 이유로 바꾼다. 연결 실패나 설정 오류 같은 것은 그대로 던진다.
    const sqlstate = sqlstateOf(err);
    if (sqlstate === null) throw err;
    return { ok: false, stage: 'execute', code: classify(sqlstate), sqlstate, message: (err as Error).message };
  }

  let rows = fetched.slice(0, maxRows);
  let truncated = fetched.length > maxRows;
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
