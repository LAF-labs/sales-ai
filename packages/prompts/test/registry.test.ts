// 프롬프트 레지스트리의 단위 시험: 레포의 실제 파일이 검사를 통과하는가, 검사가 틀린 입력을 잡는가.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { loadRegistry, normalizeText, parseModelMap, parseTaskPrompt, RegistryError, TASK_OUTPUTS, validateRegistry, type Registry } from '../src/index.ts';

const ROOT = new URL('../../../prompts', import.meta.url).pathname;

test('레포의 프롬프트 파일: 모두 읽히고 검사에 걸리는 것이 없다', () => {
  const reg = loadRegistry(ROOT);
  assert.deepEqual(validateRegistry(reg), []);
  // 출력 계약이 있는 과제는 모두 프롬프트 파일이 있다
  const tasks = reg.tasks.flatMap((t) => t.tasks.map((x) => x.taskKey)).sort();
  assert.deepEqual(tasks, Object.keys(TASK_OUTPUTS).sort());
  // 묶음이 가리키는 질문은 모두 있다
  const qs = new Set(reg.questions.map((q) => q.key));
  for (const s of reg.sets) for (const k of s.questions) assert.ok(qs.has(k), `${s.key} → ${k}`);
  // 업종 팩은 지식 겹을 .layer.md에서 받는다
  const general = reg.packs.find((p) => p.key === 'general');
  assert.ok(general);
  assert.equal(typeof general.content['prompt_layer'], 'string');
});

test('같은 파일은 어디서 읽어도 같은 글이다: 줄바꿈과 줄 끝 빈칸을 맞춘다', () => {
  assert.equal(normalizeText('가\r\n나  \r\n\r\n다\t\n'), '가\n나\n\n다');
  const a = parseTaskPrompt('a.md', '```json\n{"tier":"reader","tasks":{"x":{"max_tokens":10}}}\n```\n\n본문 \r\n끝\r\n');
  const b = parseTaskPrompt('a.md', '```json\n{"tier":"reader","tasks":{"x":{"max_tokens":10}}}\n```\n본문\n끝');
  assert.equal(a.systemPrompt, b.systemPrompt);
  assert.equal(a.systemPrompt, '본문\n끝');
  assert.deepEqual(a.tasks, [{ taskKey: 'x', params: { max_tokens: 10 } }]);
});

test('과제 파일 형식 오류: 설정 블록이 없거나, JSON이 아니거나, 등급이 없으면 읽지 않는다', () => {
  assert.throws(() => parseTaskPrompt('a.md', '본문만'), RegistryError);
  assert.throws(() => parseTaskPrompt('a.md', '```json\n{tier:1}\n```\n본문'), RegistryError);
  assert.throws(() => parseTaskPrompt('a.md', '```json\n{"tasks":{}}\n```\n본문'), RegistryError);
  assert.throws(() => parseTaskPrompt('a.md', '```json\n{"tier":"reader","tasks":{"x":1}}\n```\n본문'), RegistryError);
});

test('업종 팩: 지식 겹은 JSON 안에 쓰지 않는다', () => {
  const dir = mkdtempSync(join(tmpdir(), 'prompts-'));
  mkdirSync(join(dir, 'tasks'));
  mkdirSync(join(dir, 'packs'));
  writeFileSync(join(dir, 'questions.json'), '{}');
  writeFileSync(join(dir, 'question-sets.json'), '{}');
  writeFileSync(join(dir, 'packs', 'demo.json'), JSON.stringify({ title: '시험', prompt_layer: '안에 쓴 겹' }));
  assert.throws(() => loadRegistry(dir), /layer\.md/);
});

// 검사만 보는 작은 레지스트리. 한 군데씩 틀리게 만들어 그 문제가 나오는지 본다.
function base(): Registry {
  const real = loadRegistry(ROOT);
  return { ...real };
}

test('검사: 공개 레포에 두면 안 되는 글(모델 ID, 전화번호, 전자우편)을 잡는다', () => {
  const reg = base();
  const t = reg.tasks[0]!;
  const bad: Registry = {
    ...reg,
    tasks: [{ ...t, systemPrompt: `${t.systemPrompt}\n예: jev-x-test, 010-1234-5678, someone@example.com` }, ...reg.tasks.slice(1)],
  };
  const problems = validateRegistry(bad).join('\n');
  assert.match(problems, /모델 ID/);
  assert.match(problems, /전화번호/);
  assert.match(problems, /전자우편/);
});

test('검사: 판단 질문은 영어, 긍정문, 틀 질문에는 {label}', () => {
  const reg = base();
  const q = reg.questions[0]!;
  const tq = reg.questions.find((x) => x.paramKind !== null)!;
  const bad: Registry = {
    ...reg,
    questions: [
      { ...q, key: 'x.korean', instructions: '고객이 다시 전화해 달라고 했나요?' },
      { ...q, key: 'x.negative', instructions: 'Did the customer not ask for a callback?' },
      { ...tq, key: 'x.template', instructions: 'Does a concept occur in the call?' },
      { ...q, key: 'x.accept', defaultAccept: 0.2 },
      ...reg.questions,
    ],
  };
  const problems = validateRegistry(bad);
  assert.ok(problems.some((p) => p.includes('x.korean') && p.includes('영어')));
  assert.ok(problems.some((p) => p.includes('x.negative') && p.includes('부정문')));
  assert.ok(problems.some((p) => p.includes('x.template') && p.includes('{label}')));
  assert.ok(problems.some((p) => p.includes('x.accept') && p.includes('default_accept')));
});

test('검사: 과제 설정과 묶음과 팩의 구조', () => {
  const reg = base();
  const t = reg.tasks[0]!;
  const pack = reg.packs[0]!;
  const concepts = pack.content['concepts'] as Array<Record<string, unknown>>;
  const playbook = pack.content['playbook'] as { name: string; sections: Array<Record<string, unknown>> };
  const bad: Registry = {
    ...reg,
    tasks: [
      { ...t, tasks: t.tasks.map((x) => ({ ...x, params: { ...x.params, temperature: 0.2, effort: 'turbo' } })) },
      { ...t, file: 'tasks/unknown.md', tasks: [{ taskKey: 'call.unknown', params: { max_tokens: 10 } }] },
      ...reg.tasks.slice(1),
    ],
    sets: [{ key: 'x.set', tier: 'judge', questions: ['missing.q', 'missing.q'] }, ...reg.sets],
    packs: [
      {
        ...pack,
        content: {
          ...pack.content,
          concepts: [...concepts, { ...concepts[0], description: '짧음' }],
          playbook: { ...playbook, sections: [...playbook.sections, { key: 'extra', title: '추가', body: '없는 개념을 가리키는 항목', concepts: ['ghost'] }] },
          priors: { connect_rate: 1.5 },
          extra: true,
        },
      },
    ],
  };
  const problems = validateRegistry(bad).join('\n');
  assert.match(problems, /모르는 설정 temperature/);
  assert.match(problems, /effort가 틀림/);
  assert.match(problems, /출력 계약이 없는 과제 call\.unknown/);
  assert.match(problems, /없는 질문 missing\.q/);
  assert.match(problems, /같은 질문이 두 번/);
  assert.match(problems, /개념 키가 겹침/);
  assert.match(problems, /description\(판단 기준\)/);
  assert.match(problems, /없는 개념 ghost/);
  assert.match(problems, /초기값 connect_rate는 0~1/);
  assert.match(problems, /모르는 키 extra/);
});

test('검사: 출력 계약이 있는 과제의 프롬프트 파일이 빠지면 잡는다', () => {
  const reg = base();
  const bad: Registry = { ...reg, tasks: reg.tasks.filter((t) => !t.tasks.some((x) => x.taskKey === 'call.points')) };
  assert.match(validateRegistry(bad).join('\n'), /call\.points의 프롬프트 파일이 없음/);
});

test('모델 표: 등급마다 provider와 model, 움직이는 이름은 받지 않는다', () => {
  assert.deepEqual(parseModelMap({ reader: { provider: 'fake', model: 'fake-reader-v1' } }), { reader: { provider: 'fake', model: 'fake-reader-v1' } });
  assert.throws(() => parseModelMap({ reader: { provider: 'fake', model: 'fake-latest' } }), /고정/);
  assert.throws(() => parseModelMap({ reader: { provider: 'fake' } }), /provider와 model/);
  assert.throws(() => parseModelMap([]), /객체/);
});
