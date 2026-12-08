// 순수 영역의 단위 시험. 숫자 읽기, 가림, 근거 구간, 분석 만들기, 대조, 라벨, 계획, 브리프 템플릿, 관문.
// 자료는 모두 지어낸 것이다.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import type { ComprehendOutput, Segment } from '@sales-ai/contracts';
import {
  buildAnalysis,
  canonicalJson,
  evaluateGate,
  evToRanges,
  extractNumbers,
  labelCall,
  localDate,
  numberAppearsIn,
  parseKoreanNumber,
  planPoints,
  reconcile,
  redactSegments,
  renderBrief,
  resolveFactDate,
  transcriptMetrics,
  type BriefInput,
} from '../src/index.ts';

const S = (seq: number, speaker: 'R' | 'C', text: string): Segment => ({ seq, speaker, text });

test('숫자 읽기: 한글 수사, 단위, 쉼표, 소수, 낱말과 헷갈리는 글자', () => {
  assert.equal(parseKoreanNumber('삼천만'), 30_000_000);
  assert.equal(parseKoreanNumber('1억 2천만'), 120_000_000);
  assert.equal(parseKoreanNumber('1,200,000'), 1_200_000);
  assert.equal(parseKoreanNumber('1.5억'), 150_000_000);
  assert.deepEqual(extractNumbers('삼십이 평이고 예산은 300만 원이요'), [32, 3_000_000]);
  assert.deepEqual(extractNumbers('3일 뒤에 이번 주 일정 봐서'), [3]);
  assert.deepEqual(extractNumbers('이사 오기 전에'), []);
  assert.equal(numberAppearsIn(30_000_000, '삼천만 원 정도요'), true);
  assert.equal(numberAppearsIn('3천만원', '삼천만 원 정도요'), true);
  assert.equal(numberAppearsIn(40_000_000, '삼천만 원 정도요'), false);
});

test('가림: 알고 있는 이름과 번호는 띄어 쓰거나 붙여 써도 가리고, 모르는 번호와 이메일도 가린다', () => {
  const r = redactSegments(
    [
      S(0, 'R', '김하늘 고객님 맞으시죠?'),
      S(1, 'C', '네, 김 하늘이에요. 번호는 010 0000 1234, 회사는 01000001234요.'),
      S(2, 'C', '남편 번호는 010-9999-8888이고 메일은 sky@example.com 이에요.'),
      S(3, 'R', '하늘 님, 감사합니다.'),
    ],
    { names: ['김하늘'], phones: ['010-0000-1234'] },
  );
  const all = r.segments.map((s) => s.text).join('\n');
  assert.ok(!/하늘|0000|9999|sky@/.test(all), all);
  assert.equal(r.counts.phone, 3);
  assert.equal(r.counts.email, 1);
  assert.equal(r.counts.name, 3);
  assert.deepEqual(
    r.segments.map((s) => [s.seq, s.speaker]),
    [
      [0, 'R'],
      [1, 'C'],
      [2, 'C'],
      [3, 'R'],
    ],
  );
});

test('근거 번호: 없는 번호는 버리고 이어진 번호는 한 구간으로, 남는 것이 없으면 null', () => {
  assert.deepEqual(evToRanges([5, 3, 4, 99, -1, 8], 10), [
    { from_seq: 3, to_seq: 5 },
    { from_seq: 8, to_seq: 8 },
  ]);
  assert.equal(evToRanges([12], 10), null);
  assert.equal(evToRanges([], 10), null);
});

test('전사 지표: 화자별 발화 수, 영업사원 글자 비중, 영업사원이 이어 말한 가장 긴 길이', () => {
  const m = transcriptMetrics([S(0, 'R', '가나다라'), S(1, 'R', '마바'), S(2, 'C', '사아'), S(3, 'R', '자')]);
  assert.equal(m.segments, 4);
  assert.equal(m.rep_segments, 3);
  assert.equal(m.customer_segments, 1);
  assert.equal(m.longest_rep_run, 2);
  assert.equal(m.rep_char_share, 0.78); // 7/9, 소수 둘째 자리
});

const SEGMENTS: Segment[] = [
  S(0, 'R', '예산은 어느 정도 생각하세요?'),
  S(1, 'C', '삼천만 원 정도요. 다른 데가 더 싸던데요.'),
  S(2, 'R', '자재 등급 차이를 보여드릴게요.'),
  S(3, 'C', '내일 오후에 다시 전화 주세요.'),
];
const COMPREHEND: ComprehendOutput = {
  summary: '예산 3천만 원, 가격 비교 중',
  situation: { text: '가격 비교 중', ev: [1] },
  facts: [
    { key: 'budget', value: 30_000_000, ev: [1] },
    { key: 'budget', value: 50_000_000, ev: [1] }, // 근거에 없는 숫자
    { key: 'area', value: 32, ev: [9] }, // 없는 발화
    { key: 'unknown', value: 'x', ev: [1] }, // 목록에 없는 사실
  ],
  commitments: [{ by: 'rep', what: '비교표 발송', slot: null, ev: [2] }],
  callback: { slot: { day: { kind: 'relative', amount: 1, unit: 'day' }, part: 'afternoon', time: null, approx: true }, ev: [3] },
  concepts: [
    { key: 'price_objection', ev: [1] },
    { key: 'price_objection', ev: [1] }, // 중복은 한 번만
    { key: 'not_a_concept', ev: [1] },
  ],
  strength: null,
};

test('분석 만들기: 근거가 실재하고 숫자가 근거에 있는 사실만 남기고, 버린 이유를 센다', () => {
  const { analysis, dropped } = buildAnalysis({
    segments: SEGMENTS,
    comprehend: COMPREHEND,
    conceptKeys: new Set(['price_objection', 'value_frame']),
    facts: [
      { key: 'budget', dtype: 'number' },
      { key: 'area', dtype: 'number' },
    ],
    callDate: '2026-12-08',
  });
  assert.deepEqual(analysis.facts, [{ key: 'budget', value: 30_000_000, evidence: [{ from_seq: 1, to_seq: 1 }] }]);
  assert.deepEqual(dropped, { no_evidence: 1, number_mismatch: 1, unknown_concept: 1, unknown_fact: 1 });
  assert.deepEqual(analysis.conceptCandidates.map((c) => c.key), ['price_objection']);
  assert.deepEqual(analysis.callbackSlot?.evidence, [{ from_seq: 3, to_seq: 3 }]);
});

test('날짜 사실: 월·일에 통화 날짜로 연도를 붙이고, 그 날이 근거에 없으면 버린다', () => {
  const segs = [S(0, 'R', '입주는 언제세요?'), S(1, 'C', '3월 15일이요.')];
  const base = { ...COMPREHEND, facts: [], commitments: [], callback: null, concepts: [], situation: null };
  const run = (value: string) =>
    buildAnalysis({ segments: segs, comprehend: { ...base, facts: [{ key: 'move_date', value, ev: [1] }] }, conceptKeys: new Set(), facts: [{ key: 'move_date', dtype: 'date' }], callDate: '2026-12-08' });
  assert.deepEqual(run('03-15').analysis.facts, [{ key: 'move_date', value: '2027-03-15', evidence: [{ from_seq: 1, to_seq: 1 }] }]);
  assert.equal(run('03-16').dropped.number_mismatch, 1);
  assert.equal(run('내년 봄').dropped.number_mismatch, 1);
});

test('대조: 관찰은 큰 쪽 확신도, 약한 것은 버림. 확인 카드는 애매한 결정 항목이 먼저, 최대 2장', () => {
  const { analysis } = buildAnalysis({
    segments: SEGMENTS,
    comprehend: COMPREHEND,
    conceptKeys: new Set(['price_objection', 'value_frame']),
    facts: [{ key: 'budget', dtype: 'number' }],
    callDate: '2026-12-08',
  });
  const out = reconcile({
    segments: SEGMENTS,
    analysis,
    scan: {
      questions: [
        { key: 'dnc_requested', p: 0.5 },
        { key: 'callback_requested', p: 0.6 },
        { key: 'purchase_intent', p: 0.1 },
      ],
      concepts: [
        { key: 'price_objection', p: 0.3 },
        { key: 'value_frame', p: 0.1 },
        { key: 'ghost', p: 0.9 },
      ],
    },
    scanSource: 'jev',
    gateB: null,
    conceptKeys: new Set(['price_objection', 'value_frame']),
    haikuPrecision: {},
  });
  // 가격 반론: 훑기 0.3 < 이해 후보 기본 정밀도 0.6 → 0.6, 출처는 이해. 자재 비교: 0.1 → 버림. 모르는 개념은 버림.
  assert.deepEqual(
    out.observations.map((o) => [o.conceptKey, o.confidence, o.basis, o.source]),
    [['price_objection', 0.6, 'comprehend', 'llm']],
  );
  assert.deepEqual(out.dropped, { unknown_concept: 1, low_weight: 1 });
  assert.deepEqual(
    out.cards.map((c) => [c.rank, c.kind, c.itemKey]),
    [
      [1, 'decision', 'dnc_requested'],
      [2, 'decision', 'callback_requested'],
    ],
  );
  // 재통화 요청 카드는 그 말을 한 고객 발화를 가리킨다.
  assert.deepEqual(out.cards[1]?.evidence, [{ from_seq: 3, to_seq: 3 }]);
});

test('통화 라벨: 다른 사람 > 짧은 통화의 대화 성립 > 긴 통화. 결과는 연락 거부 > 구매 의사 > 재통화 > 거절', () => {
  assert.deepEqual(labelCall({ short: false, gateB: null, decisions: { other_person: 0.9, dnc_requested: 0.95 } }), {
    conversationClass: 'wrong_person',
    outcome: null,
  });
  assert.deepEqual(labelCall({ short: true, gateB: { questions: [{ key: 'conversation', p: 0.4 }] }, decisions: {} }), {
    conversationClass: 'brief',
    outcome: null,
  });
  assert.deepEqual(labelCall({ short: true, gateB: null, decisions: {} }).conversationClass, 'brief');
  assert.deepEqual(labelCall({ short: false, gateB: null, decisions: { purchase_intent: 0.85, callback_requested: 0.9, dnc_requested: 0.81 } }), {
    conversationClass: 'conversation',
    outcome: 'do_not_contact',
  });
  assert.equal(labelCall({ short: false, gateB: null, decisions: { purchase_intent: 0.85, callback_requested: 0.9 } }).outcome, 'positive');
  assert.equal(labelCall({ short: false, gateB: null, decisions: { purchase_intent: 0.79, declined: 0.8 } }).outcome, 'declined');
});

test('포인트 계획: 대화가 아니거나 닫힌 문의는 만들지 않고, 다음 통화가 오늘이면 실시간, 아니면 배치, 난수가 비율 아래면 대조군', () => {
  const base = {
    connected: true,
    conversationClass: 'conversation' as const,
    leadStatus: 'in_progress',
    nextCallAt: '2026-12-08T07:00:00Z',
    now: '2026-12-08T01:30:00Z',
    timeZone: 'Asia/Seoul',
    controlDraw: 0.5,
    controlShare: 0.3,
  };
  assert.deepEqual(planPoints(base), { run: true, lane: 'realtime', control: false });
  assert.deepEqual(planPoints({ ...base, nextCallAt: '2026-12-08T15:30:00Z' }), { run: true, lane: 'batch', control: false }); // 서울 12-09 00:30
  assert.deepEqual(planPoints({ ...base, controlDraw: 0.29 }), { run: true, lane: 'realtime', control: true });
  assert.deepEqual(planPoints({ ...base, conversationClass: 'brief' }), { run: false, reason: 'not_conversation' });
  assert.deepEqual(planPoints({ ...base, leadStatus: 'won' }), { run: false, reason: 'closed' });
  assert.deepEqual(planPoints({ ...base, nextCallAt: null }), { run: false, reason: 'no_next_call' });
  assert.equal(localDate('2026-12-08T15:30:00Z', 'Asia/Seoul'), '2026-12-09');
});

const BRIEF: BriefInput = {
  kind: 'followup',
  lead: { id: 'l1', formAnswers: [] },
  campaign: null,
  analysis: { id: 'a1', situation: '가격 비교 중', strength: '자재 차이로 이야기를 돌림' },
  card: {
    id: 'c1',
    facts: [
      { key: 'budget', label: '예산', value: '30000000', stale: false, conflict: false },
      { key: 'area', label: '평수', value: '32', stale: true, conflict: false },
    ],
    objections: [{ key: 'price_objection', label: '가격 부담' }],
    commitments: [{ by: 'rep', what: '비교표 발송' }],
    toAsk: [],
  },
  obstacleStats: [{ statId: 's1', conceptKey: 'price_objection', nLeads: 12, rate: 0.25 }],
  tracks: [],
  missed: { judgePassId: 'j1', label: '가격 응대' },
  points: {
    id: 'p1',
    obstacle: { text: '배우자와 상의가 남음', evidence: [{ from_seq: 4, to_seq: 4 }] },
    items: [{ title: '비교표 확인', why: '보내기로 함', opener: '비교표 보셨어요?', track: null, evidence: [{ from_seq: 2, to_seq: 2 }] }],
    avoid: null,
  },
  controlArm: false,
};

test('브리프 템플릿: 칸은 출처가 있을 때만, 오래된 사실 표시, 통계 문장, 대조군에는 포인트를 넣지 않는다', () => {
  const b = renderBrief(BRIEF);
  assert.deepEqual(b.cells.map((c) => c.slot), ['situation', 'facts', 'obstacles', 'commitments']);
  assert.equal(b.cells[1]?.text, '예산: 30000000 · 평수: 32(오래됨)');
  assert.equal(b.cells[2]?.text, '가격 부담(같은 반론 문의 12건, 성사 25%)');
  assert.ok(b.cells.every((c) => c.src.length > 0));
  assert.equal(b.focus?.points.length, 1);
  assert.equal(b.focus?.obstacle?.text, '배우자와 상의가 남음');
  assert.equal(b.coaching.missed?.text, '놓친 것: 가격 응대');
  assert.equal(renderBrief({ ...BRIEF, controlArm: true }).focus, null);
  // 포인트 없음(빈 판)이면 AI 판단 묶음 자체를 보이지 않는다
  assert.equal(renderBrief({ ...BRIEF, points: { id: 'p2', obstacle: null, items: [], avoid: null } }).focus, null);
  // 같은 입력이면 같은 브리프(바이트까지)
  assert.equal(canonicalJson(renderBrief(BRIEF)), canonicalJson(renderBrief(structuredClone(BRIEF))));
});

test('날짜 사실: 모델은 월·일만, 연도는 통화 날짜 31일 전 이후로 처음 오는 날', () => {
  assert.equal(resolveFactDate('03-15', '2026-12-08'), '2027-03-15');
  assert.equal(resolveFactDate('11-28', '2026-12-08'), '2026-11-28'); // 막 지난 날은 그해
  assert.equal(resolveFactDate('11-01', '2026-12-08'), '2027-11-01'); // 31일보다 전이면 다음 해
  assert.equal(resolveFactDate('01-05', '2026-01-20'), '2026-01-05');
  assert.equal(resolveFactDate('12-30', '2026-01-20'), '2025-12-30');
  assert.equal(resolveFactDate('02-30', '2026-12-08'), null);
  assert.equal(resolveFactDate('2027-03-15', '2026-12-08'), '2027-03-15');
  assert.equal(resolveFactDate('3월 15일', '2026-12-08'), null);
});

test('변경 관문: 표본, 비열등(-2%p), 원가 110%, 지연 예산을 코드가 판정한다', () => {
  const base = { n: 400, recall: 0.9, precision: 0.9, costPerCallUsd: 0.01, p95LatencyMs: 4000 };
  assert.deepEqual(evaluateGate('shadow', base, base, 5000), { passed: true, reasons: [] });
  assert.deepEqual(evaluateGate('shadow', { ...base, n: 299, recall: 0.87, costPerCallUsd: 0.0111, p95LatencyMs: 6000 }, base, 5000).reasons, [
    'sample_below_min:299<300',
    'recall_inferior',
    'cost_over_110pct',
    'p95_over_budget',
  ]);
  assert.equal(evaluateGate('gold', { ...base, n: 50 }, null, 5000).passed, true);
});

test('정규 JSON: 키 순서와 상관없이 같은 값은 같은 글', () => {
  assert.equal(canonicalJson({ b: 1, a: [2, { d: 3, c: 4 }] }), canonicalJson({ a: [2, { c: 4, d: 3 }], b: 1 }));
  assert.notEqual(canonicalJson([1, 2]), canonicalJson([2, 1]));
});
