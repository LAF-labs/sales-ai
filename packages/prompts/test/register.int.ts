// 등록기의 통합 시험: 레포의 실제 프롬프트와 업종 팩을 실제 스키마에 등록하고, 일반 팩을 새 고객사에 복사한다.
// db/tests/with_db.sh 안에서만 돈다. 같은 DB를 쓰는 다른 시험(파이프라인 황금 시험)과 동시에 돌 수 있으므로,
// 이 파일은 자기 모델 표(fake-reg-*)를 써서 프롬프트 버전과 판단 묶음이 겹치지 않게 하고, 상태를 올리지 않는다.
// 질문 정의와 업종 팩은 내용이 같으면 같은 행이라 다른 시험과 함께 쓴다: 이 파일은 그 둘의 상태를 단정하지 않는다.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { PlatformDb, type Database } from '@sales-ai/db';
import { adminExec, adminQuery, testDatabase, testEnv } from '@sales-ai/db/testing';
import { loadRegistry, registerAll, type ModelMap, type Registry } from '../src/index.ts';

const env = testEnv();
const skip = env === null ? 'db/tests/with_db.sh 밖에서는 건너뜀' : false;

const ROOT = new URL('../../../prompts', import.meta.url).pathname;
const MODELS: ModelMap = {
  reader: { provider: 'fake', model: 'fake-reg-reader-v1' },
  points: { provider: 'fake', model: 'fake-reg-points-v1' },
  judge: { provider: 'fake', model: 'fake-reg-judge-v1' },
};
const TENANT = 'e2000000-0000-4000-8000-000000000001';

let platform: PlatformDb;
let db: Database;
let reg: Registry;
const q = <R extends Record<string, unknown>>(sql: string, values: readonly unknown[] = []) => adminQuery<R>(env!, sql, values);

before(() => {
  if (env === null) return;
  platform = new PlatformDb({ connectionString: env.platformUrl });
  db = testDatabase(env);
  reg = loadRegistry(ROOT);
});
after(async () => {
  await platform?.close();
  await db?.close();
});

test('등록: 모든 정의가 초안으로 들어가고, 다시 돌리면 아무것도 새로 만들지 않는다', { skip }, async () => {
  const first = await registerAll(platform, reg, MODELS);
  const prompts = first.items.filter((i) => i.kind === 'prompt');
  assert.deepEqual(prompts.map((i) => i.key).sort(), ['call.comprehend', 'call.gate_b_fallback', 'call.points', 'call.scan_fallback']);
  // 이 파일의 모델 표로 만든 버전은 이 파일만 만든다: 처음에는 새로, 상태는 초안
  assert.ok(prompts.every((i) => i.created));
  const rows = await q<{ task_key: string; status: string; model: string; content_hash: string; has_schema: boolean }>(
    `select task_key, status, model, content_hash, output_schema is not null as has_schema
     from platform.prompt_version where id = any($1::uuid[]) order by task_key`,
    [prompts.map((i) => i.id)],
  );
  assert.ok(rows.every((r) => r.status === 'draft' && r.has_schema && /^[0-9a-f]{64}$/.test(r.content_hash)));
  assert.equal(rows.find((r) => r.task_key === 'call.points')?.model, 'fake-reg-points-v1');
  const sets = first.items.filter((i) => i.kind === 'question_set');
  assert.deepEqual(sets.map((i) => i.key).sort(), ['call.gate_b', 'call.scan']);
  const setRows = await q<{ key: string; status: string; model: string; n: number }>(
    `select s.key, s.status, s.model, (select count(*)::int from platform.question_set_member m where m.set_id = s.id) as n
     from platform.question_set s where s.id = any($1::uuid[]) order by s.key`,
    [sets.map((i) => i.id)],
  );
  assert.deepEqual(setRows, [
    { key: 'call.gate_b', status: 'draft', model: 'fake-reg-judge-v1', n: 4 },
    { key: 'call.scan', status: 'draft', model: 'fake-reg-judge-v1', n: 7 },
  ]);

  const again = await registerAll(platform, reg, MODELS);
  assert.equal(again.created, 0);
  assert.deepEqual(
    again.items.map((i) => [i.kind, i.key, i.version]),
    first.items.map((i) => [i.kind, i.key, i.version]),
  );
});

test('등록: 글이 바뀐 과제만 다음 번호의 새 버전이 되고, 초안은 경로에 올릴 수 없다', { skip }, async () => {
  const before = await registerAll(platform, reg, MODELS);
  const old = before.items.find((i) => i.kind === 'prompt' && i.key === 'call.points')!;
  const changed: Registry = {
    ...reg,
    tasks: reg.tasks.map((t) => (t.tasks.some((x) => x.taskKey === 'call.points') ? { ...t, systemPrompt: `${t.systemPrompt}\n\n(시험으로 덧붙인 줄)` } : t)),
  };
  const r = await registerAll(platform, changed, MODELS);
  assert.equal(r.created, 1);
  const next = r.items.find((i) => i.kind === 'prompt' && i.key === 'call.points')!;
  assert.ok(next.created && next.version > old.version && next.id !== old.id);
  // 같은 과제의 다른 버전은 그대로다
  const [prev] = await q<{ status: string }>('select status from platform.prompt_version where id = $1', [old.id]);
  assert.equal(prev?.status, 'draft');

  // 초안은 어느 차선에도 올릴 수 없다(경로표 트리거). 관문을 거쳐 상태를 올린 뒤에만 된다.
  await assert.rejects(
    adminExec(env!, `insert into platform.prompt_route (task_key, channel, lane, prompt_version_id) values ('call.points', 'it-reg', 'shadow', $1)`, [next.id]),
    /cannot serve lane/,
  );
  // 등록한 버전의 글은 고칠 수 없다(상태만 바꾼다)
  await assert.rejects(adminExec(env!, `update platform.prompt_version set system_prompt = system_prompt || 'x' where id = $1`, [next.id]));
});

test('일반 업종 팩: 실제 팩을 새 고객사에 복사한다(개념은 켜고, 플레이북은 리더 승인을 기다리는 초안)', { skip }, async () => {
  const r = await registerAll(platform, reg, MODELS);
  const pack = r.items.find((i) => i.kind === 'pack' && i.key === 'general')!;
  // 팩을 켜는 일은 관문의 몫이다. 시험에서는 직접 올린다(같은 행을 다른 시험이 올려도 결과는 같다).
  await adminExec(env!, `update platform.industry_pack set status = 'active' where key = 'general' and version = $1`, [pack.version]);
  await adminExec(env!, `insert into platform.tenant (id, slug, name, status, industry_pack_key) values ($1, 'it-reg-pack', '팩 등록 시험', 'active', 'general')`, [TENANT]);

  const ctx = { tenantId: TENANT, membershipId: null, role: 'system' as const };
  const applied = await db.withTenant(ctx, async (tx) => (await tx.query<{ r: Record<string, unknown> }>('select app.apply_industry_pack() as r')).rows[0]!.r);
  const content = reg.packs.find((p) => p.key === 'general')!.content as {
    concepts: unknown[];
    fields: unknown[];
    playbook: { sections: Array<{ key: string; concepts?: string[] }> };
  };
  assert.equal(applied['pack'], `general@${pack.version}`);
  assert.equal(applied['concepts'], content.concepts.length);
  assert.equal(applied['fields'], content.fields.length);
  assert.equal(applied['follow_up_policy'], true);
  assert.ok(applied['playbook_version_id']);

  // 플레이북 항목의 개념 키는 모두 이 고객사의 개념 id로 바뀌었다(빠진 것 없음). 상태는 초안.
  const [pv] = await q<{ status: string; sections: Array<{ key: string; concept_ids: string[] }> }>(
    'select status, sections from kb.playbook_version where tenant_id = $1 and id = $2',
    [TENANT, applied['playbook_version_id']],
  );
  assert.equal(pv?.status, 'draft');
  assert.deepEqual(pv?.sections.map((s) => s.key), content.playbook.sections.map((s) => s.key));
  for (const s of content.playbook.sections) {
    const got: { concept_ids: string[] } | undefined = pv?.sections.find((x) => x.key === s.key);
    assert.equal(got?.concept_ids.length, (s.concepts ?? []).length, `플레이북 ${s.key}의 개념`);
  }
  const concepts = await q<{ n: number; active: number; pack: number }>(
    `select count(*)::int as n, count(*) filter (where status = 'active')::int as active, count(*) filter (where origin = 'pack')::int as pack
     from kb.concept where tenant_id = $1`,
    [TENANT],
  );
  assert.deepEqual(concepts[0], { n: content.concepts.length, active: content.concepts.length, pack: content.concepts.length });
  // 사실 항목은 고객사 상한(30) 안이고, 통화에서 뽑는 항목으로 들어갔다
  const [facts] = await q<{ n: number }>(`select count(*)::int as n from core.custom_field_def where tenant_id = $1 and extract_from_calls and status = 'active'`, [TENANT]);
  assert.equal(facts?.n, content.fields.length);

  // 다시 불러도 바뀌지 않는다
  const again = await db.withTenant(ctx, async (tx) => (await tx.query<{ r: Record<string, unknown> }>('select app.apply_industry_pack() as r')).rows[0]!.r);
  assert.deepEqual([again['concepts'], again['fields'], again['playbook_version_id'], again['follow_up_policy']], [0, 0, null, false]);
});
