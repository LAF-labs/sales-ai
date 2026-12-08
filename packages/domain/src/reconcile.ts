// 대조(코드): 이해(Haiku)와 전체 훑기(Jev) 또는 관문 B의 결과를 전사본과 맞춰
// 관찰(확률 가중), 결정 항목, 확인 카드(최대 2장), 저장할 통화 분석을 만든다. 규칙: docs/design/08 3장.
import type {
  ComprehendOutput,
  DecisionKey,
  EvidenceRange,
  GateBOutput,
  ScanOutput,
  Segment,
  Slot,
} from '@sales-ai/contracts';
import { evToRanges, segmentsIn } from './lines.ts';
import { extractNumbers, numberAppearsIn } from './korean-number.ts';
import { resolveFactDate } from './plan.ts';

export const RECONCILE_VERSION = 1;

export interface FactDef {
  readonly key: string;
  readonly dtype: 'text' | 'number' | 'boolean' | 'date' | 'select' | 'multiselect';
}

// 이해 단계의 출력을 저장할 형태로 바꾼다(근거 번호 → 구간, 숫자·날짜 원문 대조, 개념 목록 확인).
export interface AnalysisInput {
  readonly segments: readonly Segment[]; // 가린 전사본
  readonly comprehend: ComprehendOutput;
  readonly conceptKeys: ReadonlySet<string>; // 쓰는(active, dormant) 개념
  readonly facts: readonly FactDef[];
  readonly callDate: string; // 통화 날짜(고객사 시간대, YYYY-MM-DD). 날짜 사실의 연도를 정한다
}

export type AnalysisDrops = Readonly<Record<'no_evidence' | 'number_mismatch' | 'unknown_concept' | 'unknown_fact', number>>;

// 대조: 저장한 통화 분석과 전체 훑기(또는 관문 B)를 합쳐 관찰, 결정 항목, 확인 카드를 만든다.
export interface ReconcileInput {
  readonly segments: readonly Segment[];
  readonly analysis: AnalysisOut | null; // 이해가 실패하거나 거절되면 null
  readonly scan: ScanOutput | null; // 긴 통화
  readonly scanSource: 'jev' | 'llm'; // 훑기를 판단 모델이 했는지, 대체 과제(생성형 모델)가 했는지
  readonly gateB: GateBOutput | null; // 짧은 통화
  readonly conceptKeys: ReadonlySet<string>;
  // 개념별로 보정한 Haiku 후보의 정밀도(사람의 수정과 비교). 없으면 기본값.
  readonly haikuPrecision: Readonly<Record<string, number>>;
}

export interface ObservationOut {
  readonly conceptKey: string;
  readonly confidence: number;
  readonly source: 'jev' | 'llm';
  readonly basis: 'scan' | 'comprehend'; // 확신도를 정한 쪽(훑기 확률, 이해 후보의 정밀도)
  readonly evidence: EvidenceRange[];
}

export interface CardOut {
  readonly rank: 1 | 2;
  readonly kind: 'decision' | 'callback_time' | 'number';
  readonly itemKey: string;
  readonly probability: number | null;
  readonly proposed: unknown;
  readonly evidence: EvidenceRange[];
}

// ai.call_analysis에 넣을 형태(근거는 구간). DB 트리거가 같은 규칙으로 한 번 더 거른다.
export interface AnalysisOut {
  readonly summary: string;
  readonly situation: { text: string; evidence: EvidenceRange[] } | null;
  readonly strength: { text: string; evidence: EvidenceRange[] } | null;
  readonly facts: Array<{ key: string; value: unknown; evidence: EvidenceRange[] }>;
  readonly commitments: Array<{ by: 'rep' | 'customer'; what: string; slot: Slot | null; evidence: EvidenceRange[] }>;
  readonly callbackSlot: { slot: Slot; evidence: EvidenceRange[] } | null;
  readonly conceptCandidates: Array<{ key: string; evidence: EvidenceRange[] }>;
}

export interface ReconcileOutput {
  readonly observations: ObservationOut[];
  readonly decisions: Partial<Record<DecisionKey, number>>;
  readonly cards: CardOut[];
  readonly dropped: Readonly<Record<'unknown_concept' | 'low_weight', number>>;
}

export const MIN_WEIGHT = 0.2;
export const DEFAULT_HAIKU_PRECISION = 0.6;
export const CARD_BAND = { low: 0.35, high: 0.8 } as const;
const MAX_CARDS = 2;

// 결정 항목의 카드 순서(결과가 무거운 것부터)
const DECISION_ORDER: readonly DecisionKey[] = ['dnc_requested', 'callback_requested', 'purchase_intent', 'declined', 'other_person'];

// 결정 항목 카드가 가리킬 발화를 찾는 낱말(판단 모델은 근거 구간을 주지 않는다). 못 찾으면 고객의 첫 발화.
const DECISION_HINT: Readonly<Record<DecisionKey, RegExp>> = {
  dnc_requested: /(전화|연락).{0,6}(하지\s?마|말아|그만|안\s?하셨|끊|사절)|번호.{0,4}(지워|삭제)|수신\s?거부/,
  callback_requested: /(다시|나중에|이따|내일|다음에).{0,8}(전화|연락|주세요|주실래요|할게요)/,
  purchase_intent: /(할게요|하겠습니다|신청|계약|구매|결제|진행해\s?주세요)/,
  declined: /(필요\s?없|관심\s?없|안\s?할|됐어요|괜찮습니다|생각\s?없)/,
  other_person: /(잘못\s?거|아닌데요|그런\s?사람|모르는\s?사람|번호\s?바뀌)/,
};

// 고객의 말에서 시간 표현을 찾는다(재통화 시점 카드의 세 번째 신호).
const TIME_EXPR =
  /(내일|모레|글피|다음\s?주|이번\s?주|주말|평일|[월화수목금토일]요일|오전|오후|저녁|아침|점심|[0-9]+\s?시|[0-9]+\s?일\s?(뒤|후)|[0-9]+\s?월\s?[0-9]+\s?일|월초|월말|중순|다음\s?달)/;
// 금액처럼 보이는 숫자(원, 만 원 단위)와 날짜
const AMOUNT_EXPR = /[0-9영공일이삼사오육칠팔구십백천만억,.\s]+\s?(원|만\s?원)/;

export function buildAnalysis(input: AnalysisInput): { analysis: AnalysisOut; dropped: AnalysisDrops } {
  const n = input.segments.length;
  const dropped = { no_evidence: 0, number_mismatch: 0, unknown_concept: 0, unknown_fact: 0 };
  const c = input.comprehend;
  const textOf = (r: EvidenceRange[]) => segmentsIn(input.segments, r).map((s) => s.text).join(' ');
  const factDef = new Map(input.facts.map((f) => [f.key, f]));

  // 근거 없는 항목, 근거에 없는 숫자를 버린다.
  const seen = new Set<string>();
  const line = (l: { text: string; ev: number[] } | null) => {
    if (!l) return null;
    const evidence = evToRanges(l.ev, n);
    if (!evidence) {
      dropped.no_evidence++;
      return null;
    }
    return { text: l.text, evidence };
  };
  const facts: AnalysisOut['facts'] = [];
  for (const f of c.facts) {
    // 닫힌 사실 목록(core.custom_field_def.extract_from_calls)에 없는 키는 저장하지 않는다.
    const def = factDef.get(f.key);
    if (!def) {
      dropped.unknown_fact++;
      continue;
    }
    const evidence = evToRanges(f.ev, n);
    if (!evidence) {
      dropped.no_evidence++;
      continue;
    }
    if (def.dtype === 'number' && (typeof f.value === 'number' || typeof f.value === 'string')) {
      if (!numberAppearsIn(f.value, textOf(evidence))) {
        dropped.number_mismatch++;
        continue;
      }
    }
    let value: unknown = f.value;
    if (def.dtype === 'date') {
      // 모델은 월·일만 낸다. 연도는 통화 날짜로 정하고, 그 날(일)이 근거 발화에 숫자로 있어야 한다.
      const iso = typeof f.value === 'string' ? resolveFactDate(f.value, input.callDate) : null;
      if (iso === null || !extractNumbers(textOf(evidence)).includes(Number(iso.slice(8, 10)))) {
        dropped.number_mismatch++;
        continue;
      }
      value = iso;
    }
    facts.push({ key: f.key, value, evidence });
  }
  const commitments: AnalysisOut['commitments'] = [];
  for (const m of c.commitments) {
    const evidence = evToRanges(m.ev, n);
    if (!evidence) {
      dropped.no_evidence++;
      continue;
    }
    commitments.push({ by: m.by, what: m.what, slot: m.slot, evidence });
  }
  let callbackSlot: AnalysisOut['callbackSlot'] = null;
  if (c.callback) {
    const evidence = evToRanges(c.callback.ev, n);
    if (evidence) callbackSlot = { slot: c.callback.slot, evidence };
    else dropped.no_evidence++;
  }
  const conceptCandidates: AnalysisOut['conceptCandidates'] = [];
  for (const k of c.concepts) {
    if (!input.conceptKeys.has(k.key)) {
      dropped.unknown_concept++;
      continue;
    }
    const evidence = evToRanges(k.ev, n);
    if (!evidence) {
      dropped.no_evidence++;
      continue;
    }
    if (!seen.has(k.key)) {
      seen.add(k.key);
      conceptCandidates.push({ key: k.key, evidence });
    }
  }
  const analysis: AnalysisOut = {
    summary: c.summary,
    situation: line(c.situation),
    strength: line(c.strength),
    facts,
    commitments,
    callbackSlot,
    conceptCandidates: conceptCandidates.sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : 0)),
  };
  return { analysis, dropped };
}

export function reconcile(input: ReconcileInput): ReconcileOutput {
  const dropped = { unknown_concept: 0, low_weight: 0 };
  const analysis = input.analysis;
  const haikuConcepts = new Map((analysis?.conceptCandidates ?? []).filter((x) => input.conceptKeys.has(x.key)).map((x) => [x.key, x.evidence]));

  // 1. 관찰: max(Jev 확률, Haiku 후보면 그 개념의 Haiku 정밀도). 0.2 미만은 버린다.
  const jev = new Map<string, number>();
  for (const x of input.scan?.concepts ?? []) {
    if (input.conceptKeys.has(x.key)) jev.set(x.key, x.p);
    else dropped.unknown_concept++;
  }
  const keys = [...new Set([...jev.keys(), ...haikuConcepts.keys()])].sort();
  const observations: ObservationOut[] = [];
  for (const key of keys) {
    const pj = jev.get(key) ?? 0;
    const ph = haikuConcepts.has(key) ? (input.haikuPrecision[key] ?? DEFAULT_HAIKU_PRECISION) : 0;
    const w = Math.max(pj, ph);
    if (w < MIN_WEIGHT) {
      dropped.low_weight++;
      continue;
    }
    const fromScan = pj >= ph;
    observations.push({
      conceptKey: key,
      confidence: w,
      source: fromScan ? input.scanSource : 'llm',
      basis: fromScan ? 'scan' : 'comprehend',
      evidence: haikuConcepts.get(key) ?? [],
    });
  }

  // 2. 결정 항목
  const decisions: Partial<Record<DecisionKey, number>> = {};
  for (const q of input.scan?.questions ?? []) {
    if ((DECISION_ORDER as readonly string[]).includes(q.key)) decisions[q.key as DecisionKey] = q.p;
  }
  for (const q of input.gateB?.questions ?? []) {
    if ((DECISION_ORDER as readonly string[]).includes(q.key)) decisions[q.key as DecisionKey] = q.p;
  }

  // 3. 확인 카드 후보: 결정 항목(애매한 확률) > 재통화 시점 > 숫자. 최대 2장.
  const candidates: Array<Omit<CardOut, 'rank'>> = [];
  const anchor = firstCustomerSegment(input.segments);
  for (const key of DECISION_ORDER) {
    const p = decisions[key];
    if (p === undefined || p < CARD_BAND.low || p > CARD_BAND.high) continue;
    const hint = input.segments.find((s) => s.speaker === 'C' && DECISION_HINT[key].test(s.text));
    const evidence = hint ? { from_seq: hint.seq, to_seq: hint.seq } : anchor;
    if (evidence) candidates.push({ kind: 'decision', itemKey: key, probability: p, proposed: null, evidence: [evidence] });
  }
  const timeSeg = input.segments.find((s) => s.speaker === 'C' && TIME_EXPR.test(s.text));
  const jevCallback = decisions.callback_requested ?? 0;
  if (analysis?.callbackSlot || jevCallback >= CARD_BAND.low || timeSeg) {
    const evidence = analysis?.callbackSlot?.evidence ?? (timeSeg ? [{ from_seq: timeSeg.seq, to_seq: timeSeg.seq }] : anchor ? [anchor] : null);
    if (evidence) {
      candidates.push({
        kind: 'callback_time',
        itemKey: 'callback',
        probability: analysis?.callbackSlot ? null : jevCallback || null,
        proposed: analysis?.callbackSlot?.slot ?? null,
        evidence,
      });
    }
  }
  const covered = new Set((analysis?.facts ?? []).flatMap((f) => segmentsIn(input.segments, f.evidence).map((s) => s.seq)));
  const amountSeg = input.segments.find((s) => s.speaker === 'C' && !covered.has(s.seq) && AMOUNT_EXPR.test(s.text));
  if (amountSeg) {
    const value = extractNumbers(amountSeg.text).find((x) => x >= 1000) ?? null;
    if (value !== null) {
      candidates.push({
        kind: 'number',
        itemKey: 'amount',
        probability: null,
        proposed: { fact_key: null, value },
        evidence: [{ from_seq: amountSeg.seq, to_seq: amountSeg.seq }],
      });
    }
  }
  const cards = candidates.slice(0, MAX_CARDS).map((x, i) => ({ ...x, rank: (i + 1) as 1 | 2 }));

  return { observations, decisions, cards, dropped };
}

function firstCustomerSegment(segments: readonly Segment[]): EvidenceRange | null {
  const s = segments.find((x) => x.speaker === 'C') ?? segments[0];
  return s ? { from_seq: s.seq, to_seq: s.seq } : null;
}

// 통화 라벨(코드): 대화 종류와 AI 결과 표시. 결과 표시는 권장이고 사람이 결과 버튼으로 확정한다(DB가 사람 값을 덮지 않는다).
//   다른 사람: 다른 사람 확률이 확인 카드 상한(0.8) 이상
//   짧은 통화: 관문 B의 대화 성립 확률이 0.5 이상이면 대화, 아니면 짧은 통화(관문 B가 없으면 짧은 통화)
//   긴 통화: 대화
//   결과 표시: 연락 거부 > 구매 의사 > 재통화 요청 > 거절 순으로 상한 이상인 첫 항목. 구매 의사는 "긍정"까지만 표시한다(구매 확정은 사람).
export interface CallLabel {
  readonly conversationClass: 'conversation' | 'brief' | 'wrong_person';
  readonly outcome: 'do_not_contact' | 'positive' | 'callback_requested' | 'declined' | null;
}

const OUTCOME_OF: ReadonlyArray<[DecisionKey, NonNullable<CallLabel['outcome']>]> = [
  ['dnc_requested', 'do_not_contact'],
  ['purchase_intent', 'positive'],
  ['callback_requested', 'callback_requested'],
  ['declined', 'declined'],
];

export function labelCall(p: {
  readonly short: boolean;
  readonly gateB: GateBOutput | null;
  readonly decisions: Partial<Record<DecisionKey, number>>;
}): CallLabel {
  const high = CARD_BAND.high;
  let conversationClass: CallLabel['conversationClass'];
  if ((p.decisions.other_person ?? 0) >= high) conversationClass = 'wrong_person';
  else if (p.short) conversationClass = (p.gateB?.questions.find((q) => q.key === 'conversation')?.p ?? 0) >= 0.5 ? 'conversation' : 'brief';
  else conversationClass = 'conversation';
  const hit = conversationClass === 'wrong_person' ? undefined : OUTCOME_OF.find(([k]) => (p.decisions[k] ?? 0) >= high);
  return { conversationClass, outcome: hit ? hit[1] : null };
}
