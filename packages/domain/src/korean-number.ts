// 숫자 읽기: "300만", "삼백만", "1억 2천만", "1,200,000", "1.5억". 대조 단계가 모델이 낸 숫자가 근거 발화에 실제로 있는지 본다.
// 한 글자짜리 한글 수사("이", "사")는 낱말과 헷갈리므로 단위(십·백·천·만·억·조)가 붙은 두 글자 이상만 숫자로 읽는다.

const DIGIT: Record<string, number> = { 영: 0, 공: 0, 일: 1, 이: 2, 삼: 3, 사: 4, 오: 5, 육: 6, 륙: 6, 칠: 7, 팔: 8, 구: 9 };
const SMALL: Record<string, number> = { 십: 10, 백: 100, 천: 1000 };
const BIG: Record<string, number> = { 만: 1e4, 억: 1e8, 조: 1e12 };

const RUN = /[0-9][0-9,]*(?:\.[0-9]+)?|[영공일이삼사오육륙칠팔구십백천만억조]/y;
const UNIT = /[십백천만억조]/;
const SMALL_UNIT = /[십백천]/;
const BIG_UNIT = /[만억조]/;
const KDIGIT = /[영공일이삼사오육륙칠팔구]/;
const ADIGIT = /[0-9]/;

// 숫자 덩어리를 찾는다. 한글 수사는 바로 뒤에 단위가 오거나 바로 앞이 십·백·천일 때만 숫자다
// ("3일"의 "일", "이번"의 "이"는 숫자가 아니다). 큰 단위 뒤의 공백 하나는 덩어리 안에 둔다("1억 2천만").
function tokens(text: string): string[] {
  const out: string[] = [];
  let cur = '';
  const flush = () => {
    if (cur.trim() !== '') out.push(cur.trim());
    cur = '';
  };
  for (let i = 0; i < text.length; i++) {
    const ch = text[i] as string;
    const next = text[i + 1] ?? '';
    const prev = cur[cur.length - 1] ?? '';
    if (ADIGIT.test(ch) || ((ch === ',' || ch === '.') && ADIGIT.test(prev) && ADIGIT.test(next))) {
      cur += ch;
    } else if (UNIT.test(ch)) {
      cur += ch;
    } else if (KDIGIT.test(ch) && (UNIT.test(next) || SMALL_UNIT.test(prev))) {
      cur += ch;
    } else if (ch === ' ' && BIG_UNIT.test(prev) && (ADIGIT.test(next) || KDIGIT.test(next) || SMALL_UNIT.test(next))) {
      cur += ch;
    } else {
      flush();
    }
  }
  flush();
  return out;
}

// 한 덩어리를 읽는다. 읽을 수 없으면 null.
export function parseKoreanNumber(token: string): number | null {
  const s = token.replace(/\s+/g, '');
  if (s === '') return null;
  let total = 0;
  let section = 0;
  let current: number | null = null;
  RUN.lastIndex = 0;
  let i = 0;
  while (i < s.length) {
    RUN.lastIndex = i;
    const m = RUN.exec(s);
    if (!m) return null;
    const t = m[0];
    i += t.length;
    if (/^[0-9]/.test(t)) {
      if (current !== null) return null; // 숫자 두 덩어리가 단위 없이 붙음
      current = Number(t.replace(/,/g, ''));
      if (!Number.isFinite(current)) return null;
    } else if (t in DIGIT) {
      if (current !== null) return null;
      current = DIGIT[t] as number;
    } else if (t in SMALL) {
      section += (current ?? 1) * (SMALL[t] as number);
      current = null;
    } else if (t in BIG) {
      section += current ?? 0;
      total += (section === 0 ? 1 : section) * (BIG[t] as number);
      section = 0;
      current = null;
    } else {
      return null;
    }
  }
  return total + section + (current ?? 0);
}

function isNumberToken(t: string): boolean {
  if (/[0-9]/.test(t)) return true;
  const s = t.replace(/\s+/g, '');
  return s.length >= 2 && /[십백천만억조]/.test(s);
}

// 글에서 숫자를 모두 읽는다(나온 순서).
export function extractNumbers(text: string): number[] {
  const out: number[] = [];
  for (const t of tokens(text)) {
    if (!isNumberToken(t)) continue;
    const n = parseKoreanNumber(t);
    if (n !== null) out.push(n);
  }
  return out;
}

// 모델이 낸 값(숫자 또는 "300만원" 같은 글)이 글 안의 숫자와 같은가.
export function numberAppearsIn(value: number | string, text: string): boolean {
  const want = typeof value === 'number' ? value : firstNumber(value);
  if (want === null) return false;
  return extractNumbers(text).some((n) => Math.abs(n - want) < 1e-9 * Math.max(1, Math.abs(want)));
}

function firstNumber(s: string): number | null {
  const ns = extractNumbers(s);
  return ns.length > 0 ? (ns[0] as number) : null;
}
