// 공급자별 어댑터 고르기. 경로표의 provider가 정한다. Jev는 얼리 액세스라 어댑터 자리만 있고,
// 같은 계약(질문 목록 → 질문별 확률)을 Haiku로 구현한 대체 과제(…_fallback)를 경로표에 둔다.
import { ZERO_USAGE, type ModelClient, type ModelRequest, type ModelResult } from './types.ts';

export class NotConfiguredClient implements ModelClient {
  readonly provider: string;
  constructor(provider: string) {
    this.provider = provider;
  }
  async complete(): Promise<ModelResult> {
    return {
      ok: false,
      failure: 'not_configured',
      code: `${this.provider}_not_configured`,
      retryable: false,
      model: null,
      usage: ZERO_USAGE,
      stopReason: null,
      refusalCategory: null,
      latencyMs: 0,
    };
  }
}

export class ProviderRouter implements ModelClient {
  readonly clients: Readonly<Record<string, ModelClient>>;
  constructor(clients: Readonly<Record<string, ModelClient>>) {
    this.clients = clients;
  }
  complete(req: ModelRequest, opts: { readonly realtime: boolean }): Promise<ModelResult> {
    const c = this.clients[req.route.provider] ?? new NotConfiguredClient(req.route.provider);
    return c.complete(req, opts);
  }
}
