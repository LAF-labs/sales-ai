// Claude 어댑터. 모델 SDK를 import하는 곳은 이 패키지뿐이다(scripts/check-deps.mjs).
// API 형태는 2026-11 공식 문서 기준이다. 모델의 가격, 한도, 파라미터는 구현과 배포 전에 공식 문서로 다시 확인한다.
import Anthropic from '@anthropic-ai/sdk';
import { buildParams, FALLBACK_BETA } from './request.ts';
import { ZERO_USAGE, type BatchClient, type ModelClient, type ModelRequest, type ModelResult, type Usage } from './types.ts';

interface RawUsage {
  input_tokens: number;
  output_tokens: number;
  cache_read_input_tokens?: number | null;
  cache_creation_input_tokens?: number | null;
  cache_creation?: { ephemeral_5m_input_tokens?: number; ephemeral_1h_input_tokens?: number } | null;
}

export function mapUsage(u: RawUsage | null | undefined): Usage {
  if (!u) return ZERO_USAGE;
  const w5 = u.cache_creation?.ephemeral_5m_input_tokens ?? null;
  const w1 = u.cache_creation?.ephemeral_1h_input_tokens ?? null;
  return {
    input: u.input_tokens,
    output: u.output_tokens,
    cacheRead: u.cache_read_input_tokens ?? 0,
    // 나눠 받지 못하면 전부 1시간 쓰기로 둔다. 이 앱의 캐시 구획은 모두 1시간이고, 싼 5분 단가로 잡아 원가를 낮춰 보지 않는다.
    cacheWrite5m: w5 ?? 0,
    cacheWrite1h: w1 ?? (w5 === null ? (u.cache_creation_input_tokens ?? 0) : 0),
  };
}

interface RawMessage {
  model: string;
  stop_reason: string | null;
  stop_details?: { category?: string | null } | null;
  content: ReadonlyArray<{ type: string; text?: string }>;
  usage: RawUsage;
}

// 응답 하나를 결과로 바꾼다. 거절과 잘림을 먼저 본다. 본문은 돌려주지만 기록하지 않는다(ai.run에는 수량만).
export function toResult(msg: RawMessage, latencyMs: number): ModelResult {
  const usage = mapUsage(msg.usage);
  const fail = (failure: 'refusal' | 'max_tokens' | 'invalid_output', code: string, retryable: boolean): ModelResult => ({
    ok: false,
    failure,
    code,
    retryable,
    model: msg.model,
    usage,
    stopReason: msg.stop_reason,
    refusalCategory: failure === 'refusal' ? (msg.stop_details?.category ?? null) : null,
    latencyMs,
  });
  if (msg.stop_reason === 'refusal') return fail('refusal', 'refusal', false);
  if (msg.stop_reason === 'max_tokens') return fail('max_tokens', 'max_tokens', true);
  const text = msg.content.filter((b) => b.type === 'text').map((b) => b.text ?? '').join('');
  try {
    return { ok: true, json: JSON.parse(text), model: msg.model, usage, stopReason: msg.stop_reason ?? 'end_turn', latencyMs };
  } catch {
    return fail('invalid_output', 'invalid_json', true);
  }
}

function apiFailure(err: unknown, latencyMs: number): ModelResult {
  const status = err instanceof Anthropic.APIError ? err.status : undefined;
  const retryable = status === undefined || status === 429 || status === 529 || (status >= 500 && status < 600);
  return {
    ok: false,
    failure: 'api_error',
    code: status === undefined ? 'network' : `http_${status}`,
    retryable,
    model: null,
    usage: ZERO_USAGE,
    stopReason: null,
    refusalCategory: null,
    latencyMs,
  };
}

export interface ClaudeClientOptions {
  readonly client?: Anthropic; // 시험이나 프록시 설정을 넣을 때
  readonly now?: () => number; // 지연 측정용 시계
}

export class ClaudeClient implements ModelClient, BatchClient {
  readonly #client: Anthropic;
  readonly #now: () => number;

  constructor(opts: ClaudeClientOptions = {}) {
    this.#client = opts.client ?? new Anthropic();
    this.#now = opts.now ?? (() => performance.now());
  }

  async complete(req: ModelRequest, opts: { readonly realtime: boolean }): Promise<ModelResult> {
    const params = buildParams(req);
    const t0 = this.#now();
    try {
      // 실시간 호출이고 경로가 허락하면 사업자 측 거절 대체를 켠다(배치에서는 쓸 수 없다).
      const msg =
        opts.realtime && req.route.params.server_fallback
          ? await this.#client.beta.messages.create({
              ...(params as unknown as Anthropic.Beta.Messages.MessageCreateParamsNonStreaming),
              betas: [FALLBACK_BETA],
              fallbacks: 'default',
            })
          : await this.#client.messages.create(params as unknown as Anthropic.Messages.MessageCreateParamsNonStreaming);
      return toResult(msg as unknown as RawMessage, this.#now() - t0);
    } catch (err) {
      return apiFailure(err, this.#now() - t0);
    }
  }

  async submit(items: ReadonlyArray<{ customId: string; req: ModelRequest }>): Promise<string> {
    const batch = await this.#client.messages.batches.create({
      requests: items.map((i) => ({
        custom_id: i.customId,
        params: buildParams(i.req) as unknown as Anthropic.Messages.MessageCreateParamsNonStreaming,
      })),
    });
    return batch.id;
  }

  async collect(batchId: string): Promise<{ done: false } | { done: true; results: ReadonlyMap<string, ModelResult> }> {
    const batch = await this.#client.messages.batches.retrieve(batchId);
    if (batch.processing_status !== 'ended') return { done: false };
    const results = new Map<string, ModelResult>();
    for await (const r of await this.#client.messages.batches.results(batchId)) {
      if (r.result.type === 'succeeded') {
        results.set(r.custom_id, toResult(r.result.message as unknown as RawMessage, 0));
      } else {
        results.set(r.custom_id, {
          ok: false,
          failure: 'api_error',
          code: `batch_${r.result.type}`,
          retryable: r.result.type !== 'canceled',
          model: null,
          usage: ZERO_USAGE,
          stopReason: null,
          refusalCategory: null,
          latencyMs: 0,
        });
      }
    }
    return { done: true, results };
  }
}
