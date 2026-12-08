// 파이프라인의 순수한 부분: 판단 질문 펼치기, 판단 문서 형식, 카드 요약, 계획, 오류 코드. DB 없이 돈다.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { cardDigest, computePlan, errorCode, expandQuestions, fallbackAnswers, fromResults, previousDigest, questionsDigest, toDrafts, toResults, tracksDigest } from '../src/index.ts';

const SET = {
  id: 's1',
  key: 'call.scan',
  version: 1,
  model: 'fake-jev-v1',
  questions: [
    { key: 'callback_requested', version: 1, instructions: '[자리 표시]', paramKind: null },
    { key: 'concept.present', version: 1, instructions: '[{label}: {description}]', paramKind: 'concept' as const },
    { key: 'playbook.covered', version: 2, instructions: '[{label} / {description}]', paramKind: 'playbook_item' as const },
  ],
};
const CONCEPTS = [
  { id: 'c1', key: 'price_objection', ctype: 'objection', label: '가격 부담', description: '비싸다고 느낌', status: 'active' as const },
  { id: 'c2', key: 'value_frame', ctype: 'talk_track', label: '자재 비교', description: '', status: 'dormant' as const },
];

test('판단 질문 펼치기: 틀 질문은 항목마다 한 번, 순서 고정, 지시문의 이름표 채우기', () => {
  const qs = expandQuestions(SET, CONCEPTS, { items: [{ key: 'needs', title: '필요 확인', body: '왜 문의했는지' }] });
  assert.deepEqual(
    qs.map((q) => [q.key, q.version, q.param, q.text]),
    [
      ['callback_requested', 1, '', '[자리 표시]'],
      ['concept.present', 1, 'price_objection', '[가격 부담: 비싸다고 느낌]'],
      ['concept.present', 1, 'value_frame', '[자재 비교: ]'],
      ['playbook.covered', 2, 'needs', '[필요 확인 / 왜 문의했는지]'],
    ],
  );
  assert.equal(expandQuestions(SET, CONCEPTS, null).length, 3);
  // 설명이 빈 항목은 구분 기호 꼬리를 남기지 않는다
  const dash = { ...SET, questions: [{ key: 'concept.present', version: 1, instructions: 'Does this occur: {label} — {description}', paramKind: 'concept' as const }] };
  assert.deepEqual(
    expandQuestions(dash, CONCEPTS, null).map((q) => q.text),
    ['Does this occur: 가격 부담 — 비싸다고 느낌', 'Does this occur: 자재 비교'],
  );
  // 대체 과제는 같은 질문을 번호로 받고 번호로 답한다. 없는 번호와 겹친 번호는 버린다.
  assert.equal(questionsDigest(qs.slice(0, 2)), '1. [자리 표시]\n2. [가격 부담: 비싸다고 느낌]');
  assert.deepEqual(
    fallbackAnswers({ answers: [{ q: 2, p: 0.8 }, { q: 9, p: 1 }, { q: 2, p: 0.1 }, { q: 4, p: 0.3 }] }, qs),
    [
      { key: 'concept.present', param: 'price_objection', p: 0.8 },
      { key: 'playbook.covered', param: 'needs', p: 0.3 },
    ],
  );
});

test('짚을 포인트: 화법 번호는 보여 준 화법의 항목 키로, 없는 번호는 표시를 남겨 트리거가 버리게', () => {
  const tracks = [
    { playbookVersionId: 'pv1', itemKey: 'price', obstacleKey: 'price_objection', label: '가격 응대', body: '얻는 것과 견준다', statId: null, rate: 0.42, n: 31 },
  ];
  assert.equal(tracksDigest(tracks), '1|price_objection|가격 응대|42%|31|얻는 것과 견준다');
  const d = toDrafts(
    {
      obstacle: { text: '배우자 동의', ev: [3, 4] },
      points: [
        { title: '가', why: '', opener: '나', track: 1, ev: [2] },
        { title: '다', why: '', opener: '라', track: 5, ev: [] },
      ],
      avoid: null,
    },
    tracks,
    10,
  );
  assert.deepEqual(d.obstacle, { text: '배우자 동의', evidence: [{ from_seq: 3, to_seq: 4 }] });
  assert.deepEqual(d.points.map((p) => p.track_key), ['price', '#5']);
  assert.deepEqual(d.points[1]?.evidence, []);
  assert.equal(previousDigest(null), 'none');
  assert.equal(previousDigest({ id: 'x', obstacle: '가격', points: [{ title: '비교표', opener: '보셨어요?' }] }), 'obstacle: 가격\n1. 비교표 | 보셨어요?');
});

test('판단 문서: 답 → 저장 형식 → 답이 되돌아오고, 저장 형식은 순서와 상관없이 같다', () => {
  const answers = [
    { key: 'concept.present', param: 'value_frame', p: 0.1 },
    { key: 'callback_requested', param: '', p: 0.9 },
    { key: 'concept.present', param: 'price_objection', p: 0.8 },
  ];
  const stored = toResults(answers);
  assert.deepEqual(stored, {
    callback_requested: { p: 0.9 },
    'concept.present': { price_objection: { p: 0.8 }, value_frame: { p: 0.1 } },
  });
  assert.equal(JSON.stringify(toResults([...answers].reverse())), JSON.stringify(stored));
  const back = fromResults(stored);
  const key = (a: { key: string; param: string }) => `${a.key}|${a.param}`;
  assert.deepEqual([...back].sort((a, b) => key(a).localeCompare(key(b))), [...answers].sort((a, b) => key(a).localeCompare(key(b))));
});

test('카드 요약: 키와 값만, 이전 값 표시, 빈 카드와 카드 없음 구분, 줄바꿈과 구분자는 한 줄로', () => {
  assert.equal(cardDigest(null), 'none');
  assert.equal(cardDigest({ facts: [], to_ask: [] }), 'empty');
  const d = cardDigest({
    contact_id: 'x',
    facts: [
      { key: 'budget', value: 30000000, at: '2026-12-01', conflict: { value: 20000000 } },
      { key: 'scope', value: ['거실', '주방'] },
      { key: 'note', value: '줄|바꿈\n있음' },
    ],
    to_ask: ['area'],
    objections: [{ key: 'price_objection', calls: 2, last_at: '2026-12-01' }],
    commitments: [{ by: 'rep', what: '비교표 발송', call_id: 'k1' }],
  });
  assert.equal(
    d,
    ['facts: budget=30000000(before:20000000); scope=거실,주방; note=줄 바꿈 있음', 'to_ask: area', 'objections: price_objection(2)', 'commitments: rep: 비교표 발송'].join('\n'),
  );
  assert.ok(!d.includes('2026-12-01') && !d.includes('k1'));
});

test('계획: 영업사원이 확정한 일정이 권장보다 먼저, 권장이 통화가 아니면 다음 통화 없음', () => {
  const base = {
    call: {
      id: 'k1', tenantId: 't', leadId: 'l', contactId: 'c', membershipId: 'm', direction: 'outbound' as const,
      startedAt: new Date('2026-12-08T01:20:00Z'), endedAt: null, talkSeconds: 300, connected: true, roundNo: 1,
      leadStatus: 'in_progress', roundCount: 1, timeZone: 'Asia/Seoul',
    },
    reconcileId: 'd1',
    label: { conversationClass: 'conversation' as const, outcome: null },
    leadStatus: 'in_progress',
    forRound: 2,
    candidates: [{ rank: 1, basis: 'customer_request', action: 'call' as const, from: '2026-12-09T07:00:00Z', to: '2026-12-09T07:30:00Z', flags: [] }],
    scheduledAt: null,
    today: '2026-12-08',
    now: '2026-12-08T01:30:00Z',
    controlDraw: 0.9,
    controlShare: 0.3,
  };
  assert.deepEqual(computePlan(base).plan, { run: true, lane: 'batch', control: false });
  const scheduled = computePlan({ ...base, scheduledAt: '2026-12-08T08:00:00Z' });
  assert.equal(scheduled.nextCallAt, '2026-12-08T08:00:00Z');
  assert.deepEqual(scheduled.plan, { run: true, lane: 'realtime', control: false });
  const closing = computePlan({ ...base, candidates: [{ rank: 1, basis: 'max_rounds', action: 'close', from: null, to: null, flags: [] }] });
  assert.equal(closing.nextCallAt, null);
  assert.deepEqual(closing.plan, { run: false, reason: 'no_next_call' });
});

test('오류 코드: pg 오류는 SQLSTATE, 나머지는 이름만. 메시지(전사 글이 섞일 수 있다)는 쓰지 않는다', () => {
  assert.equal(errorCode(Object.assign(new Error('고객이 말한 내용'), { code: '23505' })), 'pg:23505');
  const e = new TypeError('고객이 말한 내용');
  assert.equal(errorCode(e), 'exception:typeerror');
  assert.equal(errorCode(Object.assign(new Error('x'), { name: '고객 이름' })), 'exception:error');
  assert.equal(errorCode('문자열'), 'exception');
});
