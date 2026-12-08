// 모델 입력용 요약. 키와 값만 두고(이름표는 고객사 블록에 있다) id와 시각은 뺀다. 같은 카드면 같은 글이다.
// 고객 카드(ai.customer_card.card)의 형식은 110_customer_card.sql이 정한다.

type Obj = Record<string, unknown>;
const arr = (x: unknown): Obj[] => (Array.isArray(x) ? (x.filter((e) => typeof e === 'object' && e !== null) as Obj[]) : []);
const val = (x: unknown): string => (Array.isArray(x) ? x.map(String).join(',') : typeof x === 'object' && x !== null ? JSON.stringify(x) : String(x));
const oneLine = (s: string) => s.replace(/[\r\n|]+/g, ' ').trim();

export function cardDigest(card: Obj | null): string {
  if (!card) return 'none';
  const lines: string[] = [];
  const facts = arr(card['facts']).map((f) => {
    const conflict = f['conflict'] as Obj | undefined;
    return `${String(f['key'])}=${oneLine(val(f['value']))}${conflict ? `(before:${oneLine(val(conflict['value']))})` : ''}`;
  });
  if (facts.length) lines.push(`facts: ${facts.join('; ')}`);
  const toAsk = Array.isArray(card['to_ask']) ? (card['to_ask'] as unknown[]).map(String) : [];
  if (toAsk.length) lines.push(`to_ask: ${toAsk.join(', ')}`);
  const obj = arr(card['objections']).map((o) => `${String(o['key'])}(${String(o['calls'] ?? 1)})`);
  if (obj.length) lines.push(`objections: ${obj.join(', ')}`);
  const tracks = arr(card['tracks']).map((t) => String(t['key']));
  if (tracks.length) lines.push(`tracks_used: ${tracks.join(', ')}`);
  const commits = arr(card['commitments']).map((m) => `${String(m['by'])}: ${oneLine(String(m['what']))}`);
  if (commits.length) lines.push(`commitments: ${commits.join(' / ')}`);
  const prev = arr(card['previous_inquiries']).map((p) => `${String(p['status'])}${p['outcome_reason'] ? `(${String(p['outcome_reason'])})` : ''}`);
  if (prev.length) lines.push(`previous: ${prev.join(', ')}`);
  return lines.length ? lines.join('\n') : 'empty';
}
