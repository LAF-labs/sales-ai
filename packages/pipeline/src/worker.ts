// 워커: 작업 큐에서 일감을 집어(app_dispatch 연결, id만) 그 고객사의 시스템 컨텍스트에서 처리한다.
// 오류는 짧은 코드로만 남긴다(본문, 오류 메시지는 남기지 않는다: 메시지에 전사 글이 섞일 수 있다).
import { localDate } from '@sales-ai/domain';
import type { ClaimedJob, JobQueue, Tx } from '@sales-ai/db';
import { systemContext } from './context.ts';
import type { PipelineDeps } from './ports.ts';
import { pointsJob } from './points.ts';
import { collectPointsBatches, submitPointsBatch } from './points-batch.ts';
import { processCall } from './process-call.ts';

export type JobOutcome = { readonly status: 'done' } | { readonly status: 'retry' | 'dead'; readonly code: string };

export type JobHandler = (deps: PipelineDeps, job: ClaimedJob) => Promise<JobOutcome>;

const done: JobOutcome = { status: 'done' };

async function tenantToday(deps: PipelineDeps, tx: Tx): Promise<string> {
  const r = await tx.query<{ timezone: string }>('select timezone from platform.tenant where id = app.tenant_id()');
  return localDate(deps.clock().toISOString(), r.rows[0]?.timezone ?? 'Asia/Seoul');
}

export const HANDLERS: Readonly<Record<string, JobHandler>> = {
  'call.process': async (deps, job) => {
    const r = await processCall(deps, job.tenantId, job.subjectId);
    return r.status === 'retry' ? { status: 'retry', code: r.note ?? 'retry' } : done;
  },
  'points.generate': async (deps, job) => {
    const r = await pointsJob(deps, job.tenantId, job.subjectId);
    return r.status === 'retry' ? { status: 'retry', code: r.note ?? 'retry' } : done;
  },
  'points.batch_submit': async (deps, job) => {
    await submitPointsBatch(deps, job.tenantId);
    return done;
  },
  'points.batch_collect': async (deps, job) => {
    const r = await collectPointsBatches(deps, job.tenantId);
    if (r.pending) {
      // 아직 안 끝난 배치가 있으면 10분 뒤에 다시 본다(새 일감. 이 일은 끝낸다).
      await deps.db.withTenant(systemContext(job.tenantId), (tx) =>
        tx.query(`select app.enqueue_job('points.batch_collect', 'tenant', $1, now() + interval '10 minutes')`, [job.tenantId]),
      );
    }
    return done;
  },
  'customer_card.rebuild': async (deps, job) => {
    await deps.db.withTenant(systemContext(job.tenantId), (tx) => tx.query('select ai.rebuild_customer_card($1)', [job.subjectId]));
    return done;
  },
  'prompt_block.refresh': async (deps, job) => {
    await deps.db.withTenant(systemContext(job.tenantId), async (tx) => tx.query('select ai.refresh_prompt_block($1::date)', [await tenantToday(deps, tx)]));
    return done;
  },
  // 밤 스냅숏: 관계 통계, 연결률, 개념 상태, 광고 피드백 사건. 주간 후보는 고객사 시간대의 월요일에만.
  'stats.nightly': async (deps, job) => {
    await deps.db.withTenant(systemContext(job.tenantId), async (tx) => {
      const today = await tenantToday(deps, tx);
      await tx.query('select kb.refresh_relation_stats($1::date)', [today]);
      await tx.query('select core.refresh_connect_stat($1::date)', [today]);
      await tx.query('select kb.refresh_concept_status($1)', [deps.clock()]);
      await tx.query('select core.refresh_ad_feedback_events($1)', [deps.clock()]);
      if (new Date(`${today}T00:00:00Z`).getUTCDay() === 1) await tx.query('select kb.refresh_loop_candidates($1::date)', [today]);
    });
    return done;
  },
};

// 오류 코드: pg 오류면 그 SQLSTATE, 아니면 오류 이름. 메시지는 쓰지 않는다.
export function errorCode(err: unknown): string {
  if (typeof err === 'object' && err !== null) {
    const code = (err as { code?: unknown }).code;
    if (typeof code === 'string' && /^[0-9A-Z]{5}$/.test(code)) return `pg:${code.toLowerCase()}`;
    const name = (err as { name?: unknown }).name;
    if (typeof name === 'string') return `exception:${name.toLowerCase().replace(/[^a-z0-9_]/g, '').slice(0, 60) || 'error'}`;
  }
  return 'exception';
}

export interface WorkerEvent {
  readonly jobId: string;
  readonly kind: string;
  readonly tenantId: string;
  readonly status: 'done' | 'retry' | 'dead' | 'error';
  readonly code: string | null;
  readonly ms: number;
}

export interface WorkerOptions {
  readonly kinds?: readonly string[]; // 기본: HANDLERS의 전부
  readonly batchSize?: number;
  readonly handlers?: Readonly<Record<string, JobHandler>>;
  readonly onEvent?: (e: WorkerEvent) => void; // 운영 로그(코드와 id만)
}

export class Worker {
  readonly #deps: PipelineDeps;
  readonly #queue: JobQueue;
  readonly #handlers: Readonly<Record<string, JobHandler>>;
  readonly #kinds: readonly string[];
  readonly #batch: number;
  readonly #onEvent: (e: WorkerEvent) => void;

  constructor(deps: PipelineDeps, queue: JobQueue, opts: WorkerOptions = {}) {
    this.#deps = deps;
    this.#queue = queue;
    this.#handlers = opts.handlers ?? HANDLERS;
    this.#kinds = opts.kinds ?? Object.keys(this.#handlers);
    this.#batch = opts.batchSize ?? 8;
    this.#onEvent = opts.onEvent ?? (() => undefined);
  }

  // 한 번 집어 처리한다. 집은 수를 돌려준다(0이면 할 일이 없다).
  async tick(): Promise<number> {
    const jobs = await this.#queue.claim(this.#kinds, this.#batch);
    await Promise.all(jobs.map((j) => this.#handle(j)));
    return jobs.length;
  }

  // 멈추라는 신호가 올 때까지 돈다. 할 일이 없으면 idleMs 쉰다.
  async runUntil(signal: AbortSignal, idleMs = 1000): Promise<void> {
    while (!signal.aborted) {
      const n = await this.tick();
      if (n === 0) await new Promise((r) => setTimeout(r, idleMs));
    }
  }

  async #handle(job: ClaimedJob): Promise<void> {
    const t0 = performance.now();
    const handler = this.#handlers[job.kind];
    let status: WorkerEvent['status'];
    let code: string | null = null;
    try {
      if (!handler) throw Object.assign(new Error('no handler'), { name: 'NoHandler' });
      const r = await handler(this.#deps, job);
      if (r.status === 'done') {
        await this.#queue.finish(job.jobId);
        status = 'done';
      } else {
        code = r.code;
        await this.#queue.fail(job.jobId, r.code, r.status === 'retry');
        status = r.status;
      }
    } catch (err) {
      code = errorCode(err);
      await this.#queue.fail(job.jobId, code, true);
      status = 'error';
    }
    this.#onEvent({ jobId: job.jobId, kind: job.kind, tenantId: job.tenantId, status, code, ms: Math.round(performance.now() - t0) });
  }
}
