// 가림: 외부 AI 사업자에게는 가린 글만 보낸다(CLAUDE.md). 순서가 중요하다.
//   1) 알고 있는 것: 연락처의 이름과 전화번호. 가장 확실한 가림이다.
//   2) 정규식: 전화번호(숫자, 소리 나는 대로 쓴 숫자), 이메일, 주민등록번호, 카드, 계좌.
//   3) 모르는 사람 이름: 같은 프로세스 안의 작은 개체명 모델(ner 인자). 지금은 자리만 둔다.
// 가리기 전 글은 이 함수의 인자로만 들어오고 돌려주는 값에는 남지 않는다. 개수만 센다.
import type { Segment } from '@sales-ai/contracts';

export const REDACTION_VERSION = 'r1';

export type PiiKind = 'name' | 'phone' | 'email' | 'rrn' | 'card' | 'account';
const TOKEN: Record<PiiKind, string> = {
  name: '[이름]',
  phone: '[전화]',
  email: '[이메일]',
  rrn: '[주민번호]',
  card: '[카드]',
  account: '[계좌]',
};

export interface KnownPii {
  readonly names: readonly string[]; // 연락처 이름(성 포함)
  readonly phones: readonly string[]; // 연락처 전화번호(형식 무관)
}

// 개체명 모델의 자리: 글 안의 사람 이름 위치를 돌려준다.
export type NameFinder = (text: string) => ReadonlyArray<{ start: number; end: number }>;

export interface RedactResult {
  readonly segments: Segment[];
  readonly counts: Readonly<Record<PiiKind, number>>;
}

const SEP = '[-.\\s]?';
const RE: ReadonlyArray<[PiiKind, RegExp]> = [
  ['email', /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g],
  ['rrn', /(?<![0-9])[0-9]{6}\s?-\s?[1-8][0-9]{6}(?![0-9])/g],
  ['card', /(?<![0-9])(?:[0-9]{4}[-\s]?){3}[0-9]{1,4}(?![0-9])/g],
  ['phone', new RegExp(`(?<![0-9])(?:\\+?82${SEP})?0?1[016789]${SEP}[0-9]{3,4}${SEP}[0-9]{4}(?![0-9])`, 'g')],
  ['phone', new RegExp(`(?<![0-9])0(?:2|[3-6][1-5]|70|50[0-9])${SEP}[0-9]{3,4}${SEP}[0-9]{4}(?![0-9])`, 'g')],
  // 소리 나는 대로 쓴 번호: "공일공 일이삼사 오육칠팔"(한글 숫자 9자 이상, 공백 허용)
  ['phone', /(?:[공영일이삼사오육칠팔구]\s?){9,}/g],
  ['account', /(?<![0-9])[0-9]{2,6}-[0-9]{2,6}-[0-9]{2,8}(?:-[0-9]{1,4})?(?![0-9])/g],
];

function escapeRe(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

// 알고 있는 번호는 숫자 사이에 구분자가 있어도 잡는다.
function knownPhoneRe(phone: string): RegExp | null {
  const digits = phone.replace(/[^0-9]/g, '').replace(/^82/, '0');
  if (digits.length < 7) return null;
  return new RegExp(`(?<![0-9])${digits.split('').join('[-.\\s]?')}(?![0-9])`, 'g');
}

// 이름은 전체, 띄어 쓴 것, 세 글자 이름의 이름 부분(성을 뺀 두 글자)을 잡는다.
function knownNameRes(name: string): RegExp[] {
  const n = name.replace(/\s+/g, '');
  if (n.length < 2) return [];
  const forms = new Set([n, n.split('').join('\\s?')]);
  if (n.length === 3) forms.add(n.slice(1));
  return [...forms].map((f) => new RegExp(f.includes('\\s?') ? f : escapeRe(f), 'g'));
}

export function redactSegments(segments: readonly Segment[], known: KnownPii, ner?: NameFinder): RedactResult {
  const counts: Record<PiiKind, number> = { name: 0, phone: 0, email: 0, rrn: 0, card: 0, account: 0 };
  const rules: Array<[PiiKind, RegExp]> = [
    ...known.phones.map((p) => knownPhoneRe(p)).filter((r): r is RegExp => r !== null).map((r) => ['phone', r] as [PiiKind, RegExp]),
    ...known.names.flatMap((n) => knownNameRes(n)).map((r) => ['name', r] as [PiiKind, RegExp]),
    ...RE,
  ];
  const out = segments.map((seg) => {
    let text = seg.text;
    if (ner) {
      const spans = [...ner(text)].sort((a, b) => b.start - a.start);
      for (const s of spans) {
        text = text.slice(0, s.start) + TOKEN.name + text.slice(s.end);
        counts.name++;
      }
    }
    for (const [kind, re] of rules) {
      re.lastIndex = 0;
      text = text.replace(re, () => {
        counts[kind]++;
        return TOKEN[kind];
      });
    }
    return { seq: seg.seq, speaker: seg.speaker, text };
  });
  return { segments: out, counts };
}
