// 모델 과제 하나를 부른다: 경로를 풀고(app.resolve_prompt), 세 겹 앞부분을 모으고, 주 차선과 그림자를 부르고,
// 출력을 계약(contracts의 zod 스키마)으로 검사하고, ai.run 줄을 만든다. 본문은 기록하지 않는다.
//   앞부분: 공통 지시(프롬프트 버전) | 업종 팩 | 고객사 블록(그날 고정) — 같은 과제, 같은 고객사, 같은 날이면 바이트가 같다.
//   뒤:     자료 구획(<transcript> 등) + 바뀌는 값 한 줄
import {
  buildParams,
  costUsd,
  type DataSection,
  type ModelClient,
  type ModelPrice,
  type ModelRequest,
  type ModelResult,
  type PromptLayers,
  type PromptRoute,
  type RouteParams,
} from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import { canonicalJson } from '@sales-ai/domain';
import { hex, inputHash } from './hash.ts';
import type { RunRecord } from './stage.ts';

// contracts의 zod 스키마 중 이 층이 쓰는 부분만(zod를 직접 import하지 않는다).
export interface Contract<T> {
  safeParse(x: unknown): { success: true; data: T } | { success: false };
}

export interface ResolvedRoute {
  readonly route: PromptRoute;
  readonly price: ModelPrice | null;
}

export interface ResolvedTask {
  readonly taskKey: string;
  readonly routes: readonly ResolvedRoute[]; // 주 차선이 먼저. 경로가 없으면 빈 배열
  readonly mismatched: ReadonlyArray<{ readonly lane: PromptRoute['lane']; readonly isPrimary: boolean }>; // 출력 스키마가 코드와 달라 뺀 경로
  readonly pack: string; // 업종 팩의 프롬프트 겹(자리 표시)
  readonly tenant: string; // 그날의 고객사 블록
  // 입력 해시에 넣을 재료(본문 대신 id와 해시)
  readonly fingerprint: { readonly routes: ReadonlyArray<{ id: string; hash: string; model: string; lane: string }>; readonly pack: string; readonly block: string };
}

interface RouteRow {
  lane: PromptRoute['lane'];
  is_primary: boolean;
  prompt_version_id: string;
  provider: string;
  model: string;
  params: Record<string, unknown>;
  output_schema: Record<string, unknown> | null;
  content_hash: string;
  system_prompt: string;
}

const EFFORTS = new Set(['low', 'medium', 'high', 'xhigh', 'max']);

function routeParams(p: Record<string, unknown>): RouteParams {
  const max = p['max_tokens'];
  if (typeof max !== 'number' || !Number.isInteger(max) || max <= 0) throw new Error('prompt version params.max_tokens가 없음');
  const effort = p['effort'];
  return {
    max_tokens: max,
    ...(typeof effort === 'string' && EFFORTS.has(effort) ? { effort: effort as NonNullable<RouteParams['effort']> } : {}),
    ...(p['server_fallback'] === true ? { server_fallback: true } : {}),
  };
}

// 저장된 출력 스키마가 코드의 계약에서 만든 스키마와 같은가. 없으면(옛 버전) 계약 스키마를 쓰므로 같다고 본다.
// 다르면 그 버전의 지시문은 옛 계약을 설명하므로 부르지 않는다: 부르면 계약 검사에서 매번 떨어지고 원가만 낸다.
// 계약을 바꾼 배포는 새 프롬프트 버전 등록(prompts 레지스트리)과 관문을 거쳐야 그 과제가 다시 돈다.
export function schemaMatches(stored: Record<string, unknown> | null, expected: Record<string, unknown>): boolean {
  return stored === null || canonicalJson(stored) === canonicalJson(expected);
}

// 주 차선이 비었을 때의 단계 메모: 경로가 아예 없는지, 스키마가 맞지 않아 뺐는지.
export function routeGap(task: ResolvedTask): 'no_route' | 'schema_mismatch' {
  return task.mismatched.some((m) => m.isPrimary) ? 'schema_mismatch' : 'no_route';
}

// 그날(고객사 시간대)의 경로, 단가, 팩, 블록을 한 거래에서 읽는다. 블록이 없으면 만든다(그날 고정, 시스템 컨텍스트).
// 프롬프트 버전에 출력 스키마가 없으면 계약에서 만든 스키마(contracts.toApiSchema)를 쓴다.
export async function resolveTask(
  tx: Tx,
  taskKey: string,
  subjectId: string,
  asOf: string,
  defaultSchema: Record<string, unknown>,
): Promise<ResolvedTask> {
  const rows = (await tx.query<RouteRow & Record<string, unknown>>('select * from app.resolve_prompt($1, $2)', [taskKey, subjectId])).rows;
  const routes: ResolvedRoute[] = [];
  const mismatched: Array<{ lane: PromptRoute['lane']; isPrimary: boolean }> = [];
  for (const r of rows) {
    if (!schemaMatches(r.output_schema, defaultSchema)) {
      mismatched.push({ lane: r.lane, isPrimary: r.is_primary });
      continue;
    }
    const price = await loadPrice(tx, r.provider, r.model, asOf);
    routes.push({
      route: {
        lane: r.lane,
        isPrimary: r.is_primary,
        promptVersionId: r.prompt_version_id,
        provider: r.provider,
        model: r.model,
        params: routeParams(r.params),
        outputSchema: r.output_schema ?? defaultSchema,
        contentHash: r.content_hash,
        systemPrompt: r.system_prompt,
      },
      price,
    });
  }
  const pack = await tx.query<{ ref: string; layer: string }>(
    `select p.key || '@' || p.version as ref, coalesce(p.content ->> 'prompt_layer', '') as layer
     from platform.tenant t join platform.industry_pack p on p.key = t.industry_pack_key and p.status = 'active'
     where t.id = app.tenant_id() order by p.version desc limit 1`,
  );
  const hash = await tx.query<{ h: Buffer }>('select ai.refresh_prompt_block($1::date) as h', [asOf]);
  const block = await tx.query<{ content: string }>(
    `select content from ai.prompt_block where kind = 'tenant_context' and as_of = $1::date`,
    [asOf],
  );
  return {
    taskKey,
    routes,
    mismatched,
    pack: pack.rows[0]?.layer ?? '',
    tenant: block.rows[0]?.content ?? '',
    fingerprint: {
      routes: routes.map((x) => ({ id: x.route.promptVersionId, hash: x.route.contentHash, model: x.route.model, lane: x.route.lane })),
      pack: pack.rows[0]?.ref ?? '',
      block: hash.rows[0] ? hex(hash.rows[0].h) : '',
    },
  };
}

// 프롬프트 버전 하나를 경로로 읽는다(배치 결과를 받을 때: 제출할 때 쓴 버전 그대로).
export async function routeById(
  tx: Tx,
  promptVersionId: string,
  lane: PromptRoute['lane'],
  asOf: string,
  defaultSchema: Record<string, unknown>,
): Promise<ResolvedRoute | null> {
  const r = await tx.query<Omit<RouteRow, 'lane' | 'is_primary' | 'prompt_version_id'> & Record<string, unknown>>(
    'select provider, model, params, output_schema, content_hash, system_prompt from platform.prompt_version where id = $1',
    [promptVersionId],
  );
  const v = r.rows[0];
  if (!v) return null;
  return {
    route: {
      lane,
      isPrimary: lane !== 'shadow',
      promptVersionId,
      provider: v.provider,
      model: v.model,
      params: routeParams(v.params),
      outputSchema: v.output_schema ?? defaultSchema,
      contentHash: v.content_hash,
      systemPrompt: v.system_prompt,
    },
    price: await loadPrice(tx, v.provider, v.model, asOf),
  };
}

async function loadPrice(tx: Tx, provider: string, model: string, asOf: string): Promise<ModelPrice | null> {
  const r = await tx.query<Record<string, string | null>>(
    `select input_per_mtok, output_per_mtok, cache_read_per_mtok, cache_write_5m_per_mtok, cache_write_1h_per_mtok,
            batch_discount, long_input_threshold, long_input_per_mtok, long_output_per_mtok
     from platform.model_price where provider = $1 and model = $2 and effective_from <= $3::date
     order by effective_from desc limit 1`,
    [provider, model, asOf],
  );
  const p = r.rows[0];
  if (!p) return null;
  const n = (v: string | null | undefined) => (v === null || v === undefined ? null : Number(v));
  return {
    inputPerMtok: n(p['input_per_mtok']) ?? 0,
    outputPerMtok: n(p['output_per_mtok']) ?? 0,
    cacheReadPerMtok: n(p['cache_read_per_mtok']) ?? 0,
    cacheWrite5mPerMtok: n(p['cache_write_5m_per_mtok']) ?? 0,
    cacheWrite1hPerMtok: n(p['cache_write_1h_per_mtok']) ?? 0,
    batchDiscount: n(p['batch_discount']) ?? 0,
    longInputThreshold: n(p['long_input_threshold']),
    longInputPerMtok: n(p['long_input_per_mtok']),
    longOutputPerMtok: n(p['long_output_per_mtok']),
  };
}

export function requestFor(task: ResolvedTask, rr: ResolvedRoute, data: readonly DataSection[], tail: string): ModelRequest {
  const layers: PromptLayers = { common: rr.route.systemPrompt, pack: task.pack, tenant: task.tenant };
  return { taskKey: task.taskKey, route: rr.route, layers, data, tail };
}

export interface Attempt<T> {
  readonly route: PromptRoute;
  readonly result: ModelResult;
  readonly value: T | null; // 계약을 통과한 출력
  readonly failure: string | null; // 실패 코드
  readonly retryable: boolean;
}

export interface TaskOutcome<T> {
  readonly primary: Attempt<T> | null; // 경로가 없으면 null
  readonly shadows: ReadonlyArray<Attempt<T>>;
  readonly runs: readonly RunRecord[];
}

export function runRecord(task: string, rr: ResolvedRoute, req: ModelRequest | null, result: ModelResult, batch: boolean, invalid: boolean): RunRecord {
  const usage = result.usage;
  const failure = invalid ? 'invalid_output' : result.ok ? null : result.code;
  return {
    taskKey: task,
    provider: rr.route.provider,
    model: result.model ?? rr.route.model,
    promptVersionId: rr.route.promptVersionId,
    lane: rr.route.lane,
    status: failure === null ? 'ok' : !result.ok && result.failure === 'refusal' ? 'refused' : 'error',
    errorCode: failure,
    effort: rr.route.params.effort ?? null,
    stopReason: result.stopReason,
    refusalCategory: result.ok ? null : result.refusalCategory,
    usage,
    audioSeconds: null,
    costUsd: rr.price ? costUsd(usage, rr.price, { batch }) : null,
    latencyMs: result.latencyMs,
    batch,
    requestHash: req ? inputHash(buildParams(req)) : null,
  };
}

export function judgeAttempt<T>(rr: ResolvedRoute, result: ModelResult, contract: Contract<T>): Attempt<T> {
  if (!result.ok) return { route: rr.route, result, value: null, failure: result.code, retryable: result.retryable };
  const parsed = contract.safeParse(result.json);
  if (!parsed.success) return { route: rr.route, result, value: null, failure: 'invalid_output', retryable: true };
  return { route: rr.route, result, value: parsed.data, failure: null, retryable: false };
}

// 실시간 호출. 주 차선과 그림자를 함께 부른다(그림자의 실패는 결과에 영향이 없다).
// 그림자를 저장할 곳이 없는 과제(대체 과제)는 shadows: false로 부른다(쓰지 않을 원가를 내지 않는다).
export async function callTask<T>(
  client: ModelClient,
  task: ResolvedTask,
  data: readonly DataSection[],
  tail: string,
  contract: Contract<T>,
  opts: { readonly shadows?: boolean } = {},
): Promise<TaskOutcome<T>> {
  // 주 차선이 없으면 그림자도 부르지 않는다(비교할 상대가 없는 원가).
  if (!task.routes.some((r) => r.route.isPrimary)) return { primary: null, shadows: [], runs: [] };
  const routes = opts.shadows === false ? task.routes.filter((r) => r.route.isPrimary) : task.routes;
  const done = await Promise.all(
    routes.map(async (rr) => {
      const req = requestFor(task, rr, data, tail);
      const result = await client.complete(req, { realtime: true });
      const attempt = judgeAttempt(rr, result, contract);
      return { attempt, run: runRecord(task.taskKey, rr, req, result, false, result.ok && attempt.value === null) };
    }),
  );
  const primary = done.find((d) => d.attempt.route.isPrimary)?.attempt ?? null;
  return {
    primary,
    shadows: done.filter((d) => !d.attempt.route.isPrimary).map((d) => d.attempt),
    runs: done.map((d) => d.run),
  };
}
