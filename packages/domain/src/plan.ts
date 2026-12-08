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
