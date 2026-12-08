// 모델에 보낼 JSON 스키마. 구조화 출력은 모든 객체에 additionalProperties: false가 있어야 하고,
// 최소·최대·길이 같은 제약을 받지 않는다(2026-11 공식 문서 기준, 구현 전에 다시 확인).
// 그래서 zod 스키마에서 그 제약을 뺀 사본을 보내고, 받은 뒤에는 원래 스키마로 검사한다.
import { z } from 'zod';

const DROP = new Set([
  'minimum', 'maximum', 'exclusiveMinimum', 'exclusiveMaximum', 'multipleOf',
  'minLength', 'maxLength', 'pattern', 'format',
  'minItems', 'maxItems', 'uniqueItems', 'minProperties', 'maxProperties',
  '$schema', 'default', 'examples',
]);

function clean(node: unknown): unknown {
  if (Array.isArray(node)) return node.map(clean);
  if (node === null || typeof node !== 'object') return node;
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(node as Record<string, unknown>)) {
    if (DROP.has(k)) continue;
    out[k] = clean(v);
  }
  if (out['type'] === 'object') {
    out['additionalProperties'] = false;
    const props = out['properties'];
    if (props && typeof props === 'object') out['required'] = Object.keys(props);
  }
  // 정수는 integer 그대로 둔다. oneOf는 anyOf로 바꾼다(구분된 합집합).
  if ('oneOf' in out) {
    out['anyOf'] = out['oneOf'];
    delete out['oneOf'];
  }
  return out;
}

// 같은 스키마면 늘 같은 바이트가 나온다(키 순서가 고정된다). 캐시 키가 흔들리지 않게 한다.
export function toApiSchema(schema: z.ZodType): Record<string, unknown> {
  return clean(z.toJSONSchema(schema, { target: 'draft-2020-12', io: 'output' })) as Record<string, unknown>;
}
