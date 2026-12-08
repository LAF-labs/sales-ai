// 계획(코드): 짚을 포인트를 돌릴지, 실시간인지 배치인지, 대조군인지. 시각과 난수는 인자로 받는다(순수).
export const POINTS_POLICY = 'points_plan@1';

export interface PointsPlanInput {
  readonly connected: boolean;
  readonly conversationClass: 'no_answer' | 'voicemail' | 'wrong_person' | 'brief' | 'conversation' | null;
  readonly leadStatus: string; // core.lead.status
  readonly nextCallAt: string | null; // 확정 또는 권장된 다음 통화 시각(ISO). 없으면 null
  readonly now: string; // ISO
  readonly timeZone: string; // 고객사 시간대
  readonly controlDraw: number; // app.decision_draw('points_control', 문의, 차수)
  readonly controlShare: number; // 고객사 설정의 대조군 비율(0~1)
}

export type PointsPlan =
  | { readonly run: false; readonly reason: 'not_conversation' | 'closed' | 'no_next_call' }
  | { readonly run: true; readonly lane: 'realtime' | 'batch'; readonly control: boolean };

const CLOSED = new Set(['won', 'lost', 'invalid', 'do_not_contact']);

export function localDate(iso: string, timeZone: string): string {
  const f = new Intl.DateTimeFormat('en-CA', { timeZone, year: 'numeric', month: '2-digit', day: '2-digit' });
  return f.format(new Date(iso));
}

// 고객이 말한 월·일("MM-DD")에 연도를 붙인다(날짜 계산은 모델이 아니라 여기서 한다).
// 통화 날짜 31일 전 이후로 처음 오는 그 날짜를 고른다: 사실 항목은 대개 앞으로의 계획이고,
// 막 지난 날("지난달 28일에 이사했어요")은 그해로 둔다. 없는 날짜(2월 30일)나 형식이 틀리면 null.
// 이미 연도가 붙은 값("YYYY-MM-DD")은 형식만 확인하고 그대로 둔다.
export function resolveFactDate(value: string, callDate: string): string | null {
  const full = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (full) return validDate(Number(full[1]), Number(full[2]), Number(full[3]));
  const md = /^(\d{1,2})-(\d{1,2})$/.exec(value.trim());
  const call = /^(\d{4})-(\d{2})-(\d{2})$/.exec(callDate);
  if (!md || !call) return null;
  const [m, d] = [Number(md[1]), Number(md[2])];
  const callDay = Date.UTC(Number(call[1]), Number(call[2]) - 1, Number(call[3]));
  const floor = callDay - 31 * 86_400_000;
  for (const y of [Number(call[1]) - 1, Number(call[1]), Number(call[1]) + 1]) {
    const iso = validDate(y, m, d);
    if (iso !== null && Date.UTC(y, m - 1, d) >= floor) return iso;
  }
  return null;
}

function validDate(y: number, m: number, d: number): string | null {
  if (m < 1 || m > 12 || d < 1 || d > 31) return null;
  const t = new Date(Date.UTC(y, m - 1, d));
  if (t.getUTCMonth() !== m - 1 || t.getUTCDate() !== d) return null;
  return `${String(y).padStart(4, '0')}-${String(m).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
}

// 다음 통화가 예정됐거나 권장된 연결 통화에서만 돈다. 다음 통화가 오늘(고객사 시간대)이면 실시간, 아니면 배치.
// 대조군이면 포인트를 만들지 않는다(원가를 쓰지 않는다). 브리프는 포인트 없이 나간다.
export function planPoints(p: PointsPlanInput): PointsPlan {
  if (!p.connected || p.conversationClass !== 'conversation') return { run: false, reason: 'not_conversation' };
  if (CLOSED.has(p.leadStatus)) return { run: false, reason: 'closed' };
  if (p.nextCallAt === null) return { run: false, reason: 'no_next_call' };
  const control = p.controlDraw < p.controlShare;
  const lane = localDate(p.nextCallAt, p.timeZone) <= localDate(p.now, p.timeZone) ? 'realtime' : 'batch';
  return { run: true, lane, control };
}
