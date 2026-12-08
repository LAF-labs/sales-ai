// 시험용 가짜 모델. 실제 사업자를 부르지 않는다. 요청을 기록하고, 앞부분 지문으로 캐시 쓰기와 읽기를 흉내 낸다.
// 토큰 수는 글자 수로 어림한다(한국어 약 1.5자/토큰). 단계별 토큰 예산 시험에 쓴다.
import { buildParams, prefixFingerprint, userContent } from './request.ts';
import type { BatchClient, ModelClient, ModelRequest, ModelResult } from './types.ts';
import type { JudgeAnswer, JudgeClient, JudgeRequest, JudgeResult } from './judge.ts';

export const estimateTokens = (s: string) => Math.ceil(s.length / 1.5);

export type FakeResponder = (req: ModelRequest) => unknown | ModelResult;

export interface FakeCall {
  readonly taskKey: string;
  readonly model: string;
  readonly realtime: boolean;
  readonly prefix: string;
  readonly prefixTokens: number;
  readonly userTokens: number;
  readonly cacheHit: boolean;
  readonly params: ReturnType<typeof buildParams>;
}

function isResult(x: unknown): x is ModelResult {
  return typeof x === 'object' && x !== null && 'ok' in x && typeof (x as { ok: unknown }).ok === 'boolean' && 'usage' in x;
}

export class FakeModelClient implements ModelClient, BatchClient {
  readonly calls: FakeCall[] = [];
  readonly #seen = new Set<string>();
  readonly #batches = new Map<string, Map<string, ModelResult>>();

  readonly respond: FakeResponder;

  constructor(respond: FakeResponder) {
    this.respond = respond;
  }

  async complete(req: ModelRequest, opts: { readonly realtime: boolean }): Promise<ModelResult> {
    const params = buildParams(req);
    const prefix = prefixFingerprint(req);
    const prefixTokens = estimateTokens(params.system.map((s) => s.text).join(''));
    const userTokens = estimateTokens(userContent(req));
    const cacheHit = this.#seen.has(prefix);
    this.#seen.add(prefix);
    this.calls.push({ taskKey: req.taskKey, model: req.route.model, realtime: opts.realtime, prefix, prefixTokens, userTokens, cacheHit, params });
    const out = this.respond(req);
    if (isResult(out)) return out;
    const json = JSON.parse(JSON.stringify(out));
    return {
      ok: true,
      json,
      model: req.route.model,
      usage: {
        input: userTokens,
        output: estimateTokens(JSON.stringify(json)),
        cacheRead: cacheHit ? prefixTokens : 0,
        cacheWrite5m: 0,
        cacheWrite1h: cacheHit ? 0 : prefixTokens,
      },
      stopReason: 'end_turn',
      latencyMs: 1,
    };
  }

  async submit(items: ReadonlyArray<{ customId: string; req: ModelRequest }>): Promise<string> {
    const id = `fakebatch_${this.#batches.size + 1}`;
    const results = new Map<string, ModelResult>();
    for (const i of items) results.set(i.customId, await this.complete(i.req, { realtime: false }));
    this.#batches.set(id, results);
    return id;
  }

  async collect(batchId: string): Promise<{ done: false } | { done: true; results: ReadonlyMap<string, ModelResult> }> {
    const r = this.#batches.get(batchId);
    return r ? { done: true, results: r } : { done: false };
  }
}

// 시험용 가짜 판단 모델. 응답 함수가 질문별 확률을 정한다. 실패를 돌려주면 대체 경로를 시험할 수 있다.
export type FakeJudgeResponder = (req: JudgeRequest) => readonly JudgeAnswer[] | JudgeResult;

export class FakeJudge implements JudgeClient {
  readonly calls: JudgeRequest[] = [];
  readonly respond: FakeJudgeResponder;
  constructor(respond: FakeJudgeResponder) {
    this.respond = respond;
  }
  async judge(req: JudgeRequest): Promise<JudgeResult> {
    this.calls.push(req);
    const out = this.respond(req);
    if (!Array.isArray(out)) return out as JudgeResult;
    const usage = { input: estimateTokens(req.transcript) + req.questions.length * 20, output: out.length * 4, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0 };
    return { ok: true, answers: out, model: req.model, usage, latencyMs: 1 };
  }
}
