// 정렬된 JSON. 입력 해시(단계 실행 기록, 결정 기록, 브리프)는 이 문자열의 SHA-256이다(해시는 순수 영역 밖에서 계산한다).
// 객체 키는 사전 순, undefined는 뺀다. 같은 값이면 늘 같은 문자열이다.
export function canonicalJson(value: unknown): string {
  return JSON.stringify(sortDeep(value));
}

function sortDeep(v: unknown): unknown {
  if (Array.isArray(v)) return v.map(sortDeep);
  if (v === null || typeof v !== 'object') {
    if (typeof v === 'number' && !Number.isFinite(v)) throw new Error('canonicalJson: 유한하지 않은 수');
    return v;
  }
  const out: Record<string, unknown> = {};
  for (const k of Object.keys(v as Record<string, unknown>).sort()) {
    const x = (v as Record<string, unknown>)[k];
    if (x !== undefined) out[k] = sortDeep(x);
  }
  return out;
}
