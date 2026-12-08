// DB 접근의 유일한 문. 응용 코드는 고객사 컨텍스트를 건 거래 안에서만 질의한다(CLAUDE.md).
// 맨 연결이나 연결 풀은 내보내지 않는다. 이 모듈만 pg를 import한다(scripts/check-deps.mjs가 검사).

import pg from 'pg';
import {
  CONTEXT_FORMAT,
  ContextError,
  signContext,
  type ContextBinding,
  type ContextKey,
  type TenantContext,
} from './context.ts';

export interface QueryResult<R> {
  readonly rows: R[];
  readonly rowCount: number;
}

// 거래 안에서 쓸 수 있는 것은 질의 하나뿐이다. 값은 항상 매개변수로 넘긴다.
export interface Tx {
  query<R extends Record<string, unknown> = Record<string, unknown>>(
    text: string,
    values?: readonly unknown[],
  ): Promise<QueryResult<R>>;
}

export interface AnalyticsLimits {
  readonly statementTimeoutMs: number;
  readonly lockTimeoutMs: number;
  // 정렬과 해시에 쓰는 메모리. 임시 파일 상한(temp_file_limit)은 슈퍼유저 설정이라 분석 로그인 역할에 따로 건다(docs/adr/0007).
  readonly workMemKb?: number;
}

function positiveInt(n: number, what: string, max: number): number {
  if (!Number.isInteger(n) || n <= 0 || n > max) throw new ContextError(`${what} 값이 틀림: ${n}`);
  return n;
}

export interface DatabaseOptions {
  // app_rw 로그인. API와 워커가 쓴다.
  readonly connectionString: string;
  // app_analytics 로그인. 모델이 쓴 SQL만 이 연결로 돈다. 없으면 withAnalytics를 쓸 수 없다.
  readonly analyticsConnectionString?: string;
  readonly key: ContextKey;
  readonly maxConnections?: number;
}

const BINDING_SQL = 'select pid, xact_us::text as xact_us from app.ctx_binding()';

export class Database {
  readonly #pool: pg.Pool;
  readonly #analytics: pg.Pool | null;
  readonly #key: ContextKey;

  constructor(opts: DatabaseOptions) {
    this.#key = opts.key;
    this.#pool = new pg.Pool({ connectionString: opts.connectionString, max: opts.maxConnections ?? 10 });
    this.#analytics = opts.analyticsConnectionString
      ? new pg.Pool({ connectionString: opts.analyticsConnectionString, max: 4 })
      : null;
  }

  // 고객사 컨텍스트를 건 거래 하나를 연다. fn이 끝나면 커밋하고, 던지면 되돌린다.
  async withTenant<T>(ctx: TenantContext, fn: (tx: Tx) => Promise<T>): Promise<T> {
    return this.#run(this.#pool, ctx, 'read write', null, fn);
  }

  // 모델이 쓴 SQL을 돌리는 읽기 전용 거래. 분석 역할(app_analytics)로 접속한 연결만 쓴다.
  async withAnalytics<T>(ctx: TenantContext, limits: AnalyticsLimits, fn: (tx: Tx) => Promise<T>): Promise<T> {
    if (this.#analytics === null) throw new ContextError('분석 연결이 설정되지 않음');
    return this.#run(this.#analytics, ctx, 'read only', limits, fn);
  }

  async close(): Promise<void> {
    await Promise.all([this.#pool.end(), this.#analytics?.end()]);
  }

  async #run<T>(
    pool: pg.Pool,
    ctx: TenantContext,
    mode: 'read write' | 'read only',
    limits: AnalyticsLimits | null,
    fn: (tx: Tx) => Promise<T>,
  ): Promise<T> {
    const client = await pool.connect();
    let broken: Error | undefined;
    try {
      await client.query(`begin isolation level read committed ${mode}`);
      const b = await client.query<{ pid: number; xact_us: string }>(BINDING_SQL);
      const row = b.rows[0];
      if (!row) throw new ContextError('연결 식별자를 받지 못함');
      const binding: ContextBinding = { pid: row.pid, xactUs: row.xact_us };
      const token = signContext(this.#key, ctx, binding);
      // SET은 매개변수를 받지 않는다. 값은 서명 형식(영문 소문자, 숫자, 점, 줄표)만 통과했으므로 글자 그대로 넣는다.
      if (!CONTEXT_FORMAT.test(token)) throw new ContextError('서명 값 형식이 틀림');
      await client.query(`set local app.ctx = '${token}'`);
      if (limits !== null) {
        await client.query(`set local statement_timeout = ${positiveInt(limits.statementTimeoutMs, 'statement_timeout', 60_000)}`);
        await client.query(`set local lock_timeout = ${positiveInt(limits.lockTimeoutMs, 'lock_timeout', 10_000)}`);
        await client.query(`set local work_mem = ${positiveInt(limits.workMemKb ?? 16_384, 'work_mem', 262_144)}`);
      }
      const tx: Tx = {
        query: async <R extends Record<string, unknown>>(text: string, values: readonly unknown[] = []) => {
          // 확장 프로토콜만 쓴다. 서버가 한 번에 문장 하나만 받는다(여러 문장을 이어 붙여도 거부된다).
          // pg 8은 queryMode를 받지만 @types/pg에는 아직 없다.
          const config: pg.QueryConfig<unknown[]> & { queryMode: 'extended' } = {
            text,
            values: [...values],
            queryMode: 'extended',
          };
          const r = await client.query<R>(config);
          return { rows: r.rows, rowCount: r.rowCount ?? 0 };
        },
      };
      const out = await fn(tx);
      await client.query('commit');
      return out;
    } catch (err) {
      try {
        await client.query('rollback');
      } catch (rollbackErr) {
        broken = rollbackErr as Error;
      }
      throw err;
    } finally {
      // 되돌리기에 실패한 연결은 풀에 돌려보내지 않고 버린다.
      client.release(broken);
    }
  }
}
