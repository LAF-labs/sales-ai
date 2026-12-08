// 작업 큐의 디스패처 쪽. app_dispatch로 접속한 연결로 claim/finish/fail 함수만 부른다(025_jobs.sql).
// 이 연결은 일감의 id만 본다. 일 자체는 그 고객사로 시스템 컨텍스트를 건 거래(Database.withTenant)에서 한다.
import pg from 'pg';

export interface ClaimedJob {
  readonly jobId: string;
  readonly tenantId: string;
  readonly kind: string;
  readonly subjectType: 'call' | 'lead' | 'contact' | 'tenant';
  readonly subjectId: string;
  readonly attempt: number;
}

export interface JobQueueOptions {
  readonly connectionString: string; // app_dispatch 로그인
  readonly worker: string; // 워커 이름(임대 소유자)
  readonly maxConnections?: number;
}

const WORKER = /^[A-Za-z0-9_.:-]{1,64}$/;
const ERROR_CODE = /^[a-z0-9_.:-]{1,80}$/;

export class JobQueue {
  readonly #pool: pg.Pool;
  readonly worker: string;

  constructor(opts: JobQueueOptions) {
    if (!WORKER.test(opts.worker)) throw new Error('워커 이름 형식이 틀림');
    this.worker = opts.worker;
    this.#pool = new pg.Pool({ connectionString: opts.connectionString, max: opts.maxConnections ?? 2 });
  }

  async claim(kinds: readonly string[], limit: number): Promise<ClaimedJob[]> {
    const r = await this.#pool.query<{
      job_id: string;
      tenant_id: string;
      kind: string;
      subject_type: ClaimedJob['subjectType'];
      subject_id: string;
      attempt: number;
    }>('select * from platform.claim_jobs($1::text[], $2, $3)', [[...kinds], limit, this.worker]);
    return r.rows.map((x) => ({
      jobId: x.job_id,
      tenantId: x.tenant_id,
      kind: x.kind,
      subjectType: x.subject_type,
      subjectId: x.subject_id,
      attempt: x.attempt,
    }));
  }

  async finish(jobId: string): Promise<boolean> {
    const r = await this.#pool.query<{ ok: boolean }>('select platform.finish_job($1, $2) as ok', [jobId, this.worker]);
    return r.rows[0]?.ok === true;
  }

  // 오류는 짧은 코드만 남긴다(본문이 들어갈 자리가 없다). 형식에 맞지 않으면 'error'로 둔다.
  async fail(jobId: string, code: string, retryable: boolean): Promise<string | null> {
    const safe = ERROR_CODE.test(code) ? code : 'error';
    const r = await this.#pool.query<{ s: string | null }>('select platform.fail_job($1, $2, $3, $4) as s', [
      jobId,
      this.worker,
      safe,
      retryable,
    ]);
    return r.rows[0]?.s ?? null;
  }

  async close(): Promise<void> {
    await this.#pool.end();
  }
}
