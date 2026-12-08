// 단계 등록제와 러너(docs/design/08 1.2).
//   단계 = {이름, 버전, 입력 해시 재료, 실행, 저장, 다시 읽기}. 단계끼리 부르지 않고 processCall이 순서대로 러너에 넘긴다.
//   러너가 멱등(같은 버전, 같은 입력의 첫 성공이 정본), 기록(ai.stage_run, ai.run), 원가 집계를 맡는다.
//   모델 호출은 거래 밖에서 하고, 산출물 저장과 단계 기록은 한 거래에서 한다(둘 중 하나만 남는 일이 없다).
import type { Usage } from '@sales-ai/ai';
import type { Database, TenantContext, Tx } from '@sales-ai/db';
import { inputHash } from './hash.ts';

export type StageStatus = 'ok' | 'skipped' | 'failed' | 'refused';

// ai.run 한 줄. 본문은 없고 수량, 모델, 차선, 원가만 있다.
export interface RunRecord {
  readonly taskKey: string;
  readonly provider: string;
  readonly model: string;
  readonly promptVersionId: string | null;
  readonly lane: 'active' | 'canary' | 'shadow' | null;
  readonly status: 'ok' | 'error' | 'refused' | 'timeout' | 'skipped';
  readonly errorCode: string | null;
  readonly effort: string | null;
  readonly stopReason: string | null;
  readonly refusalCategory: string | null;
  readonly usage: Usage;
  readonly audioSeconds: number | null;
  readonly costUsd: number | null;
  readonly latencyMs: number;
  readonly batch: boolean;
  readonly requestHash: Buffer | null;
}

export interface StageOutcome<O> {
  readonly status: StageStatus;
  readonly output: O | null; // ok일 때만 값
  readonly note: string | null; // 짧은 코드(건너뛴 이유, 오류 코드). 본문을 넣지 않는다
  readonly retryable: boolean; // failed일 때 다시 해 볼 만한지
  readonly runs: readonly RunRecord[];
}

export interface PersistMeta {
  readonly callId: string;
  readonly stageRunId: string;
  readonly runIds: readonly string[]; // outcome.runs와 같은 순서
}

// I: 입력, R: run이 만든 것(저장할 것), O: 다음 단계가 받는 것(저장된 것을 다시 읽은 것).
// 다음 단계는 늘 저장된 그대로를 받는다: 처음 돌 때와 정본을 다시 읽을 때 결과가 같고, DB 트리거가 거른 뒤의 값이다.
export interface Stage<I, R, O = R> {
  readonly name: string;
  readonly version: number;
  // 입력 해시의 재료: 이 단계가 읽는 것의 id와 해시(본문이 아니라). 바뀌면 다시 돈다.
  hashInput(input: I): unknown;
  run(input: I): Promise<StageOutcome<R>>;
  // ok인 산출물을 업무 테이블에 쓰고 대표 행의 id를 돌려준다(쓸 것이 없으면 null). 단계 기록과 같은 거래다.
  persist(tx: Tx, input: I, output: R, meta: PersistMeta): Promise<string | null>;
  // 업무 테이블에서 산출물을 읽는다. 저장 직후(같은 거래)와 정본을 다시 쓸 때 부른다.
  load(tx: Tx, ref: string | null): Promise<O>;
}

export interface StageResult<O> {
  readonly status: StageStatus;
  readonly output: O | null;
  readonly ref: string | null; // 업무 테이블 행 id(ai.stage_run.output_ref)
  readonly note: string | null;
  readonly retryable: boolean;
  readonly cached: boolean;
  readonly costUsd: number;
}

export const okOutcome = <O>(output: O, runs: readonly RunRecord[] = []): StageOutcome<O> => ({
  status: 'ok',
  output,
  note: null,
  retryable: false,
  runs,
});
export const skipOutcome = <O>(note: string, runs: readonly RunRecord[] = []): StageOutcome<O> => ({
  status: 'skipped',
  output: null,
  note,
  retryable: false,
  runs,
});

const NOTE = /^[a-z0-9_.:-]{1,80}$/;
const safeNote = (n: string | null) => (n === null ? null : NOTE.test(n) ? n : 'error');
const isUniqueViolation = (e: unknown) => typeof e === 'object' && e !== null && (e as { code?: string }).code === '23505';

export class StageRunner {
  readonly #db: Database;
  readonly #ctx: TenantContext;

  constructor(db: Database, ctx: TenantContext) {
    if (ctx.role !== 'system') throw new Error('단계는 시스템 컨텍스트에서만 돈다');
    this.#db = db;
    this.#ctx = ctx;
  }

  async run<I, R, O>(callId: string, stage: Stage<I, R, O>, input: I): Promise<StageResult<O>> {
    const hash = stageHash(stage, input);
    const found = await this.#tx((tx) => findCanonical(tx, callId, stage, hash));
    if (found) return found;
    const startedAt = new Date();
    const outcome = await stage.run(input);
    return this.#commit(callId, stage, input, hash, outcome, { startedAt, openId: null });
  }

  // 결과가 나중에 오는 일(배치)의 시작: 정본이 있으면 그것을 돌려주고, 없으면 실행 중(running) 기록을 남긴다.
  // 실행 중 기록은 정본이 아니다(유일 색인 밖). finish()가 결과로 바꾼다.
  async begin<I, R, O>(callId: string, stage: Stage<I, R, O>, input: I): Promise<{ readonly done: StageResult<O> } | { readonly stageRunId: string }> {
    const hash = stageHash(stage, input);
    return this.#tx(async (tx) => {
      const found = await findCanonical(tx, callId, stage, hash);
      if (found) return { done: found };
      const r = await tx.query<{ id: string }>(
        `insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status)
         values (app.tenant_id(), $1, $2, $3, $4, 'running') returning id`,
        [callId, stage.name, stage.version, hash],
      );
      return { stageRunId: r.rows[0]!.id };
    });
  }

  // begin()으로 연 기록을 결과로 닫는다. 입력 해시는 begin() 때 것을 쓴다(그사이 카드가 바뀌어도 요청을 만든 입력이 정본의 열쇠다).
  // input은 저장(persist)에만 쓴다: 통화, 전사본, 계획 같은 바뀌지 않는 id.
  async finish<I, R, O>(stageRunId: string, callId: string, stage: Stage<I, R, O>, input: I, outcome: StageOutcome<R>): Promise<StageResult<O>> {
    const open = await this.#tx((tx) =>
      tx.query<{ input_hash: Buffer; started_at: Date }>(
        `select input_hash, started_at from ai.stage_run where id = $1 and call_id = $2 and stage = $3 and status = 'running'`,
        [stageRunId, callId, stage.name],
      ),
    );
    const row = open.rows[0];
    if (!row) throw new Error('열린 단계 기록이 없음');
    return this.#commit(callId, stage, input, row.input_hash, outcome, { startedAt: row.started_at, openId: stageRunId });
  }

  // 열린 기록을 실패로 닫는다(제출이 실패했을 때). 다음 제출에서 다시 집힌다.
  async abandon(stageRunId: string, note: string): Promise<void> {
    await this.#tx((tx) =>
      tx.query(`update ai.stage_run set status = 'failed', note = $2, finished_at = now() where id = $1 and status = 'running'`, [stageRunId, safeNote(note)]),
    );
  }

  #tx<T>(fn: (tx: Tx) => Promise<T>): Promise<T> {
    return this.#db.withTenant(this.#ctx, fn);
  }

  async #commit<I, R, O>(
    callId: string,
    stage: Stage<I, R, O>,
    input: I,
    hash: Buffer,
    outcome: StageOutcome<R>,
    at: { readonly startedAt: Date; readonly openId: string | null },
  ): Promise<StageResult<O>> {
    const cost = outcome.runs.reduce((s, r) => s + (r.costUsd ?? 0), 0);
    try {
      return await this.#tx(async (tx) => {
        const id =
          at.openId === null
            ? await insertStageRun(tx, callId, stage, hash, outcome, cost, at.startedAt)
            : await closeStageRun(tx, at.openId, outcome, cost);
        const runIds = await insertRuns(tx, callId, id, outcome.runs);
        let ref: string | null = null;
        let output: O | null = null;
        if (outcome.status === 'ok' && outcome.output !== null) {
          ref = await stage.persist(tx, input, outcome.output, { callId, stageRunId: id, runIds });
          if (ref !== null) await tx.query('update ai.stage_run set output_ref = $2 where id = $1', [id, ref]);
          output = await stage.load(tx, ref);
        }
        return { status: outcome.status, output, ref, note: outcome.note, retryable: outcome.retryable, cached: false, costUsd: cost };
      });
    } catch (err) {
      if (!isUniqueViolation(err)) throw err;
      // 다른 워커가 같은 입력의 정본을 먼저 남겼다. 이 시도의 원가는 남기고 정본을 쓴다.
      await this.#tx(async (tx) => {
        await insertRuns(tx, callId, null, outcome.runs);
        if (at.openId !== null) {
          await tx.query(`update ai.stage_run set status = 'failed', note = 'superseded', finished_at = now() where id = $1 and status = 'running'`, [at.openId]);
        }
      });
      const again = await this.#tx((tx) => findCanonical(tx, callId, stage, hash));
      if (!again) throw err;
      return again;
    }
  }
}

function stageHash<I, R, O>(stage: Stage<I, R, O>, input: I): Buffer {
  return inputHash({ stage: stage.name, version: stage.version, input: stage.hashInput(input) });
}

async function closeStageRun<R>(tx: Tx, id: string, o: StageOutcome<R>, cost: number): Promise<string> {
  const r = await tx.query<{ id: string }>(
    `update ai.stage_run set status = $2, note = $3, cost_usd = $4, finished_at = now() where id = $1 and status = 'running' returning id`,
    [id, o.status, safeNote(o.note), cost.toFixed(6)],
  );
  if (!r.rows[0]) throw new Error('열린 단계 기록을 닫지 못함');
  return id;
}

async function findCanonical<I, R, O>(tx: Tx, callId: string, stage: Stage<I, R, O>, hash: Buffer): Promise<StageResult<O> | null> {
  const r = await tx.query<{ status: StageStatus; output_ref: string | null; note: string | null; cost_usd: string }>(
    `select status, output_ref, note, cost_usd::text from ai.stage_run
     where call_id = $1 and stage = $2 and stage_version = $3 and input_hash = $4 and status in ('ok', 'skipped', 'refused')`,
    [callId, stage.name, stage.version, hash],
  );
  const row = r.rows[0];
  if (!row) return null;
  const output = row.status === 'ok' ? await stage.load(tx, row.output_ref) : null;
  return { status: row.status, output, ref: row.output_ref, note: row.note, retryable: false, cached: true, costUsd: Number(row.cost_usd) };
}

async function insertStageRun<I, R, O>(
  tx: Tx,
  callId: string,
  stage: Stage<I, R, O>,
  hash: Buffer,
  o: StageOutcome<R>,
  cost: number,
  startedAt: Date,
): Promise<string> {
  const r = await tx.query<{ id: string }>(
    `insert into ai.stage_run (tenant_id, call_id, stage, stage_version, input_hash, status, note, cost_usd, started_at, finished_at)
     values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, now()) returning id`,
    [callId, stage.name, stage.version, hash, o.status, safeNote(o.note), cost.toFixed(6), startedAt],
  );
  return r.rows[0]!.id;
}

export async function insertRuns(tx: Tx, callId: string, stageRunId: string | null, runs: readonly RunRecord[]): Promise<string[]> {
  const ids: string[] = [];
  for (const x of runs) {
    const r = await tx.query<{ id: string }>(
      `insert into ai.run (tenant_id, task_key, provider, model, prompt_version_id, subject_type, subject_id, status, error_code,
                           lane, stage_run_id, effort, stop_reason, refusal_category, input_tokens, output_tokens,
                           cache_read_tokens, cache_write_5m_tokens, cache_write_1h_tokens, audio_seconds, cost_usd,
                           latency_ms, batch, request_hash)
       values (app.tenant_id(), $1, $2, $3, $4, 'call', $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $20, $21, $22)
       returning id`,
      [
        x.taskKey,
        x.provider,
        x.model,
        x.promptVersionId,
        callId,
        x.status,
        safeNote(x.errorCode),
        x.lane,
        stageRunId,
        x.effort,
        x.stopReason,
        x.refusalCategory,
        x.usage.input,
        x.usage.output,
        x.usage.cacheRead,
        x.usage.cacheWrite5m,
        x.usage.cacheWrite1h,
        x.audioSeconds,
        x.costUsd === null ? null : x.costUsd.toFixed(6),
        Math.round(x.latencyMs),
        x.batch,
        x.requestHash,
      ],
    );
    ids.push(r.rows[0]!.id);
  }
  return ids;
}
