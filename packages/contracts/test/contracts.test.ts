// 출력 계약의 단위 시험: 모델에 보내는 스키마의 형태와, 받은 뒤의 검사.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { ComprehendOutput, GateBOutput, PointsOutput, ScanOutput, Slot, toApiSchema } from '../src/index.ts';

const DROPPED = ['minimum', 'maximum', 'minLength', 'maxLength', 'minItems', 'maxItems', 'pattern', 'format', '$schema', 'default'];

function walk(node: unknown, visit: (o: Record<string, unknown>) => void): void {
  if (Array.isArray(node)) return node.forEach((x) => walk(x, visit));
  if (node === null || typeof node !== 'object') return;
  visit(node as Record<string, unknown>);
  for (const v of Object.values(node)) walk(v, visit);
}

test('모델에 보내는 스키마: 제약을 빼고, 모든 객체를 닫고(additionalProperties: false), 모든 키를 필수로', () => {
  for (const schema of [ComprehendOutput, ScanOutput, GateBOutput, PointsOutput]) {
    const api = toApiSchema(schema);
    walk(api, (o) => {
      for (const k of DROPPED) assert.ok(!(k in o), `${k}가 남음`);
      assert.ok(!('oneOf' in o), 'oneOf가 남음');
      if (o['type'] === 'object') {
        assert.equal(o['additionalProperties'], false);
        assert.deepEqual(o['required'], Object.keys(o['properties'] as object));
      }
    });
  }
});

test('같은 계약이면 같은 바이트(캐시 앞부분이 흔들리지 않는다)', () => {
  assert.equal(JSON.stringify(toApiSchema(ComprehendOutput)), JSON.stringify(toApiSchema(ComprehendOutput)));
});

test('받은 뒤의 검사: 근거 없는 줄, 범위를 넘는 확률, 틀린 시점 칸을 거부한다', () => {
  const slot = { day: { kind: 'relative', amount: 0, unit: 'day' }, part: 'afternoon', time: { hour: 16, minute: 0 }, approx: true };
  assert.ok(Slot.safeParse(slot).success);
  assert.ok(!Slot.safeParse({ ...slot, time: { hour: 25, minute: 0 } }).success);
  const ok = {
    summary: '요약',
    situation: { text: '상황', ev: [1] },
    facts: [],
    commitments: [],
    callback: { slot, ev: [3] },
    concepts: [],
    strength: null,
  };
  assert.ok(ComprehendOutput.safeParse(ok).success);
  assert.ok(!ComprehendOutput.safeParse({ ...ok, situation: { text: '상황', ev: [] } }).success);
  assert.ok(!ScanOutput.safeParse({ questions: [{ key: 'x', p: 1.2 }], concepts: [] }).success);
  assert.ok(!GateBOutput.safeParse({ questions: [{ key: 'purchase_intent', p: 0.5 }] }).success);
  // 짚을 포인트는 길이와 개수로 거부하지 않는다(저장할 때 DB가 자르고 센다). 빈 목록만 거부한다.
  const long = { title: '가'.repeat(200), why: '', opener: '나', concept_key: null, ev: [] };
  assert.ok(PointsOutput.safeParse({ points: [long, long, long, long] }).success);
  assert.ok(!PointsOutput.safeParse({ points: [] }).success);
});
