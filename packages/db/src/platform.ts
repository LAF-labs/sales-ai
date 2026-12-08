// 플랫폼 정의(프롬프트 버전, 판단 질문, 업종 팩, 단가표)를 쓰는 연결. app_platform으로 접속한다.
// 이 역할은 platform 스키마만 쓰고 고객사 테이블에는 권한이 없다. 고객사 자료를 읽거나 쓰는 일은 Database.withTenant로 한다.
// 등록기(packages/prompts)와 운영 도구만 쓴다. 한 번의 등록은 거래 하나로 한다(중간에 실패하면 아무것도 남지 않는다).
import pg from 'pg';
import type { QueryResult, Tx } from './database.ts';

export interface PlatformDbOptions {
  readonly connectionString: string; // app_platform 로그인
}

export class PlatformDb {
  readonly #pool: pg.Pool;

  constructor(opts: PlatformDbOptions) {
    this.#pool = new pg.Pool({ connectionString: opts.connectionString, max: 1 });
  }

  async transaction<T>(fn: (tx: Tx) => Promise<T>): Promise<T> {
    const client = await this.#pool.connect();
    try {
      await client.query('begin');
      const tx: Tx = {
        query: async <R extends Record<string, unknown>>(text: string, values: readonly unknown[] = []): Promise<QueryResult<R>> => {
          const r = await client.query<R>(text, [...values]);
          return { rows: r.rows, rowCount: r.rowCount ?? 0 };
        },
      };
      const out = await fn(tx);
      await client.query('commit');
      return out;
    } catch (e) {
      await client.query('rollback').catch(() => undefined);
      throw e;
    } finally {
      client.release();
    }
  }

  async close(): Promise<void> {
    await this.#pool.end();
  }
}
