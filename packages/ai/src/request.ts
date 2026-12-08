// 요청 만들기(순수). 같은 경로, 같은 세 겹이면 앞부분의 바이트가 늘 같다(캐시 적중).
//   system: 공통 지시 | 업종 팩 | 고객사 블록 — 겹마다 1시간 캐시 구획(최대 4개 중 3개)
//   user:   자료 구획(<transcript> 등) + 맨 뒤의 바뀌는 값
// 구조화 출력(JSON 스키마)만 쓰고, 강제 tool_choice와 표본 추출 값은 보내지 않는다.
import type { ModelRequest } from './types.ts';

export const FALLBACK_BETA = 'server-side-fallback-2026-07-01';

export function escapeData(body: string): string {
  return body.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

export function userContent(req: ModelRequest): string {
  const sections = req.data.map((d) => `<${d.tag}>\n${escapeData(d.body)}\n</${d.tag}>`);
  return [...sections, req.tail].filter((x) => x !== '').join('\n\n');
}

export interface MessagesParams {
  model: string;
  max_tokens: number;
  system: Array<{ type: 'text'; text: string; cache_control: { type: 'ephemeral'; ttl: '1h' } }>;
  messages: Array<{ role: 'user'; content: string }>;
  output_config: { format: { type: 'json_schema'; schema: Record<string, unknown> }; effort?: NonNullable<ModelRequest['route']['params']['effort']> };
}

export function buildParams(req: ModelRequest): MessagesParams {
  const { route, layers } = req;
  if (!Number.isInteger(route.params.max_tokens) || route.params.max_tokens <= 0) {
    throw new Error(`prompt version ${route.promptVersionId}: max_tokens가 없음`);
  }
  const system = [layers.common, layers.pack, layers.tenant]
    .filter((t) => t.trim() !== '')
    .map((text) => ({ type: 'text' as const, text, cache_control: { type: 'ephemeral' as const, ttl: '1h' as const } }));
  return {
    model: route.model,
    max_tokens: route.params.max_tokens,
    system,
    messages: [{ role: 'user', content: userContent(req) }],
    output_config: {
      format: { type: 'json_schema', schema: route.outputSchema },
      ...(route.params.effort ? { effort: route.params.effort } : {}),
    },
  };
}

// 캐시 앞부분의 지문. 같은 고객사, 같은 날, 같은 경로면 같아야 한다(시험이 확인한다).
export function prefixFingerprint(req: ModelRequest): string {
  const p = buildParams(req);
  return JSON.stringify([p.model, p.output_config, p.system]);
}
