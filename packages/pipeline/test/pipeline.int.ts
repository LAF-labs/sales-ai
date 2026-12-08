// 통화 파이프라인의 황금 시험: 지어낸 통화를 녹음부터 브리프까지 실제 스키마에 대고 돌린다. db/tests/with_db.sh 안에서만 돈다.
// 모델, 판단 모델, 전사, 저장소는 가짜다(모델 이름도 지어낸 fake-*). 프롬프트, 판단 질문, 업종 팩의 지식 겹은
// 레포의 실제 파일(prompts/)을 등록기로 넣고 관문을 거친 것처럼 올린다. 고객사의 개념, 항목, 플레이북은 지어낸 것이다.
// 확인하는 것: 가림(이름·번호가 모델에 가지 않음), 음성 삭제 순서, 근거 검사, 차수, 재통화 권장, 짚을 포인트 차선,
// 다시 돌리면 모델을 다시 부르지 않음, 캐시 앞부분이 통화마다 같음, 판단 모델 실패 시 대체, 짧은 통화와 미연결의 갈래,
// 배치 제출·수거, 작업 큐를 거친 처리, 다른 고객사의 통화를 찾지 못함.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { gunzipSync } from 'node:zlib';
import { ZERO_USAGE, type JudgeAnswer, type JudgeRequest, type JudgeResult, type ModelRequest } from '@sales-ai/ai';
import { FakeJudge, FakeModelClient, estimateTokens } from '@sales-ai/ai/fake';
import { FieldCipher, JobQueue, PlatformDb, type Database } from '@sales-ai/db';
import { adminExec, adminQuery, testDatabase, testEnv } from '@sales-ai/db/testing';
import { toLines } from '@sales-ai/domain';
import { loadRegistry, registerAll, type ModelMap, type RegisterReport } from '@sales-ai/prompts';
import {
  Worker,
  collectPointsBatches,
  processCall,
  submitPointsBatch,
  type AudioStore,
  type PipelineDeps,
  type RawSegment,
  type Transcriber,
  type Transcription,
} from '../src/index.ts';

const env = testEnv();
const skip = env === null ? 'db/tests/with_db.sh 밖에서는 건너뜀' : false;

// ── 지어낸 자료 ──────────────────────────────────────────────────────────────
const id = (n: number) => `e1000000-0000-4000-8000-${n.toString(16).padStart(12, '0')}`;
const T = id(0x1);
const T2 = id(0x2); // 다른 고객사
const REP = id(0xa1);
const LEADER = id(0xa2);
const contact = (i: number) => id(0xc00 + i);
const lead = (i: number) => id(0x100 + i);
const call = (i: number) => id(0x200 + i);
const upload = (i: number) => id(0x300 + i);
const objectKey = (i: number) => `tenant/${T}/call-${i}.m4a`;

const NAME = '김하늘';
const PHONE = '010-0000-1234';
// 기준 시각: 2026-12-08(화) 10:30 서울. 통화는 10:20~10:25.
const NOW = new Date('2026-12-08T01:30:00Z');

const seg = (seq: number, speaker: 'R' | 'C', text: string): RawSegment => ({ seq, speaker, text, startMs: seq * 4000, endMs: seq * 4000 + 3500, confidence: 0.95 });

const MAIN: RawSegment[] = [
  seg(0, 'R', `안녕하세요, 해담 인테리어입니다. ${NAME} 고객님 맞으시죠?`),
  seg(1, 'C', '네 맞아요.'),
  seg(2, 'R', '문의 주신 거실 리모델링 건으로 연락드렸습니다.'),
  seg(3, 'C', '네, 32평 아파트인데 거실이랑 주방을 같이 하고 싶어요.'),
  seg(4, 'R', '예산은 어느 정도 생각하세요?'),
  seg(5, 'C', '삼천만 원 정도요. 근데 다른 데 견적이 더 싸게 나와서 고민이에요.'),
  seg(6, 'R', '가격 비교하시는 거 당연하죠. 저희는 자재 등급이 달라서 그 차이를 보여드릴게요.'),
  seg(7, 'C', '그럼 자재 비교표 같은 거 보내주실 수 있어요?'),
  seg(8, 'R', `네, 오늘 중으로 문자로 보내드릴게요. 번호가 ${PHONE} 맞으시죠?`),
  seg(9, 'C', '네 맞아요.'),
  seg(10, 'R', '언제 다시 연락드리면 편하실까요?'),
  seg(11, 'C', '오늘 오후 4시쯤 다시 전화 주세요.'),
  seg(12, 'R', '네 알겠습니다. 그때 비교표 보시고 말씀 나눠요.'),
  seg(13, 'C', '네 감사합니다.'),
];
const TOMORROW = MAIN.map((s) => (s.seq === 11 ? { ...s, text: '내일 오후 4시쯤 다시 전화 주세요.' } : s));
const SHORT: RawSegment[] = [
  seg(0, 'R', '안녕하세요, 해담 인테리어입니다.'),
  seg(1, 'C', '지금 운전 중이라 통화가 어려워요.'),
  seg(2, 'R', '네, 알겠습니다. 나중에 다시 연락드리겠습니다.'),
  seg(3, 'C', '네.'),
];

// 시나리오: 1 오늘 재통화(실시간 포인트), 2 내일 재통화(배치), 3 판단 모델 장애, 4 짧은 통화, 5 미연결, 6 작업 큐
const SCRIPT: Record<number, RawSegment[]> = { 1: MAIN, 2: TOMORROW, 3: MAIN, 4: SHORT, 5: [], 6: MAIN };

// ── 가짜 바깥 ────────────────────────────────────────────────────────────────
class MemoryAudio implements AudioStore {
  readonly objects = new Map<string, Buffer>();
  readonly deleted: string[] = [];
  async fetch(key: string): Promise<Buffer> {
    const b = this.objects.get(key);
    if (!b) throw Object.assign(new Error('missing'), { name: 'AudioMissing' });
    return b;
  }
  async delete(key: string): Promise<void> {
    this.objects.delete(key);
    this.deleted.push(key);
  }
}

class ScriptedTranscriber implements Transcriber {
  calls = 0;
  async transcribe(audio: Buffer): Promise<Transcription> {
    this.calls++;
    const i = Number(audio.toString('utf8').split(':')[1]);
    const segments = SCRIPT[i] ?? [];
    return { segments, provider: 'fake-stt', model: 'fake-stt-v1', durationMs: segments.length * 4000, costUsd: 0.001, latencyMs: 1 };
  }
}

const userText = (req: ModelRequest) => req.data.map((d) => d.body).join('\n');

function comprehendFor(req: ModelRequest) {
  const tomorrow = userText(req).includes('내일 오후');
  return {
    summary: req.route.model === 'fake-haiku-v2' ? '그림자 요약' : '32평 거실·주방 리모델링 문의. 예산 3천만 원, 다른 곳 견적과 비교 중.',
    situation: { text: '거실·주방 리모델링, 다른 곳 견적과 가격 비교 중', ev: [3, 5] },
    facts: [
      { key: 'budget', value: 30000000, ev: [5] },
      { key: 'area_pyeong', value: 32, ev: [3] },
      { key: 'scope', value: '거실, 주방', ev: [3] },
      { key: 'move_in', value: '내년 봄', ev: [4] }, // 고객사 사실 목록에 없는 키 → 버림
    ],
    commitments: [{ by: 'rep', what: '자재 비교표 문자 발송', slot: null, ev: [8] }],
    callback: {
      slot: { day: { kind: 'relative', amount: tomorrow ? 1 : 0, unit: 'day' }, part: 'afternoon', time: { hour: 16, minute: 0 }, approx: true },
      ev: [11],
    },
    concepts: [
      { key: 'price_objection', ev: [5] },
      { key: 'made_up_concept', ev: [5] }, // 없는 개념 → 버림
    ],
    strength: { text: '가격 비교를 인정하고 자재 등급 차이로 이야기를 돌림', ev: [6] },
  };
}

// 짚을 포인트: 화법은 보여 준 화법 목록(<tracks>)의 번호로 고른다. 근거 없는 포인트는 트리거가 버린다.
function pointsFor(req: ModelRequest) {
  const tracks = req.data.find((d) => d.tag === 'tracks')?.body ?? '';
  const price = /^(\d+)\|[^|]*\|가격 응대\|/m.exec(tracks);
  return {
    obstacle: { text: '다른 곳 견적이 더 싸다고 느낌', ev: [5] },
    points: [
      { title: '자재 비교표 확인', why: '비교표를 보고 다시 이야기하기로 함', opener: '보내드린 자재 비교표 보셨어요?', track: null, ev: [7, 8] },
      { title: '가격 차이의 이유', why: '다른 곳 견적이 더 싸다고 함', opener: '견적 차이가 어디서 나는지 같이 볼까요?', track: price ? Number(price[1]) : null, ev: [5] },
      { title: '근거 없는 포인트', why: '', opener: '아무 말', track: null, ev: [] }, // 근거 없음 → 버림
    ],
    avoid: { text: '먼저 값을 깎아 주겠다고 하지 않기', ev: [5] },
  };
}

// 대체 과제: <questions>의 번호마다 확률을 답한다. 질문 글로 판단 모델이 받은 질문을 찾아 같은 확률표를 쓴다.
// 없는 번호(99)는 코드가 버린다.
function fallbackFor(req: ModelRequest) {
  const body = req.data.find((d) => d.tag === 'questions')?.body ?? '';
  const answers = body.split('\n').flatMap((line) => {
    const m = /^(\d+)\. (.*)$/.exec(line);
    if (!m) return [];
    const jq = lastJudge?.questions.find((x) => x.text === m[2]);
    return [{ q: Number(m[1]), p: jq ? pOf(lastJudge!.taskKey, jq) : 0 }];
  });
  return { answers: [...answers, { q: 99, p: 1 }] };
}

function respond(req: ModelRequest): unknown {
  switch (req.taskKey) {
    case 'call.comprehend':
      return comprehendFor(req);
    case 'call.scan_fallback':
    case 'call.gate_b_fallback':
      return fallbackFor(req);
    case 'call.points':
      return pointsFor(req);
    default:
      throw new Error(`예상하지 않은 과제 ${req.taskKey}`);
  }
}

const SCAN_P: Record<string, number> = { callback_requested: 0.95, dnc_requested: 0.02, purchase_intent: 0.6, declined: 0.1, other_person: 0.01 };
const GATE_B_P: Record<string, number> = { conversation: 0.2, callback_requested: 0.1, dnc_requested: 0.05, other_person: 0.05 };
const PARAM_P: Record<string, number> = { price_objection: 0.9, value_frame: 0.7, needs: 0.9, budget: 0.85, price: 0.3 };
let jevDown = false;
let lastJudge: JudgeRequest | null = null;

const pOf = (taskKey: string, q: { key: string; param: string }) =>
  q.param === '' ? ((taskKey === 'call.gate_b' ? GATE_B_P : SCAN_P)[q.key] ?? 0) : (PARAM_P[q.param] ?? 0);

function judgeRespond(req: JudgeRequest): readonly JudgeAnswer[] | JudgeResult {
  lastJudge = req;
  if (jevDown) return { ok: false, failure: 'api_error', code: 'http_503', retryable: true, model: null, usage: ZERO_USAGE, latencyMs: 1 };
  return req.questions.map((q) => ({ key: q.key, param: q.param, p: pOf(req.taskKey, q) }));
}

// ── 준비 ─────────────────────────────────────────────────────────────────────
let db: Database;
let models: FakeModelClient;
let judge: FakeJudge;
let audio: MemoryAudio;
let transcriber: ScriptedTranscriber;
let deps: PipelineDeps;
const cipher = new FieldCipher(Buffer.alloc(32, 0x2a));

const CONCEPT = { price: id(0x961), value: id(0x962) };

const SEED_SQL = `
insert into platform.tenant (id, slug, name, status, industry_pack_key, settings) values
  ('${T}',  'it-pipeline',   '파이프라인 시험', 'active', 'general', '{"points": {"control_share": 0}}'),
  ('${T2}', 'it-pipeline-2', '다른 시험 고객사', 'active', null, '{}');
insert into platform.user_account (id, auth_subject, display_name) values
  ('${id(0xf1)}', 'it-sub-pipe-rep', '시험 영업'),
  ('${id(0xf2)}', 'it-sub-pipe-leader', '시험 리더'),
  ('${id(0xf3)}', 'it-sub-pipe-2', '다른 고객사 영업');
insert into core.membership (tenant_id, id, user_id, role, display_name) values
  ('${T}',  '${REP}',    '${id(0xf1)}', 'rep',    '시험 영업'),
  ('${T}',  '${LEADER}', '${id(0xf2)}', 'leader', '시험 리더'),
  ('${T2}', '${id(0xa3)}', '${id(0xf3)}', 'rep',  '다른 고객사 영업');
insert into core.follow_up_policy (tenant_id) values ('${T}');

insert into core.custom_field_def (tenant_id, entity, key, label, dtype, extract_from_calls, description, ask_rank) values
  ('${T}', 'contact', 'budget',      '예산',      'number', true, '[항목 설명 자리 표시]', 1),
  ('${T}', 'contact', 'area_pyeong', '평수',      'number', true, '[항목 설명 자리 표시]', 2),
  ('${T}', 'contact', 'scope',       '공사 범위', 'text',   true, '[항목 설명 자리 표시]', 3),
  ('${T}', 'contact', 'move_date',   '입주 시기', 'date',   true, '[항목 설명 자리 표시]', 4);
insert into kb.concept (tenant_id, id, ctype, key, label, description) values
  ('${T}', '${CONCEPT.price}', 'objection',  'price_objection', '가격 부담',     '고객이 가격이 비싸다거나 다른 곳보다 비싸다고 말함'),
  ('${T}', '${CONCEPT.value}', 'talk_track', 'value_frame',     '자재 등급 비교', '');
insert into kb.playbook (tenant_id, id, name) values ('${T}', '${id(0x971)}', '기본');
insert into kb.playbook_version (tenant_id, playbook_id, version, sections, status, approved_by, approved_at) values
  ('${T}', '${id(0x971)}', 1,
   '[{"key": "needs", "title": "필요 확인", "body": "왜 문의했는지 묻는다", "concept_ids": []},
     {"key": "budget", "title": "예산 확인", "body": "생각하는 예산 범위를 묻는다", "concept_ids": []},
     {"key": "price", "title": "가격 응대", "body": "비싸다고 하면 자재 등급과\\n공사 기간을 견주어 설명한다", "concept_ids": ["${CONCEPT.price}", "${CONCEPT.value}"]}]',
   'active', '${LEADER}', now());

insert into platform.model_price (provider, model, effective_from, input_per_mtok, output_per_mtok, cache_read_per_mtok,
                                  cache_write_5m_per_mtok, cache_write_1h_per_mtok, batch_discount, source) values
  ('fake', 'fake-haiku-v1', '2026-01-01', 1, 5, 0.1, 1.25, 2, 0.5, 'test fixture'),
  ('fake', 'fake-haiku-v2', '2026-01-01', 1, 5, 0.1, 1.25, 2, 0.5, 'test fixture'),
  ('fake', 'fake-opus-v1',  '2026-01-01', 5, 25, 0.5, 6.25, 10, 0.5, 'test fixture');
`;

// 등록기로 실제 프롬프트, 질문, 묶음, 업종 팩을 넣는다. 모델 표는 지어낸 이름이다.
// 두 번째 표(이해 모델과 판단 모델만 다름)로 다시 등록하면 그 과제만 새 버전이 생긴다: 그것을 그림자로 쓴다.
const PROMPTS = new URL('../../../prompts', import.meta.url).pathname;
const MAP: ModelMap = {
  reader: { provider: 'fake', model: 'fake-haiku-v1' },
  points: { provider: 'fake', model: 'fake-opus-v1' },
  judge: { provider: 'fake', model: 'fake-jev-v1' },
};
const NEXT: ModelMap = { ...MAP, reader: { provider: 'fake', model: 'fake-haiku-v2' }, judge: { provider: 'fake', model: 'fake-jev-v2' } };

async function seedRegistry(): Promise<void> {
  if (env === null) return;
  const platform = new PlatformDb({ connectionString: env.platformUrl });
  let main: RegisterReport;
  let next: RegisterReport;
  try {
    const reg = loadRegistry(PROMPTS);
    main = await registerAll(platform, reg, MAP);
    next = await registerAll(platform, reg, NEXT);
  } finally {
    await platform.close();
  }
  const pick = (r: RegisterReport, kind: string, key: string) => {
    const it = r.items.find((i) => i.kind === kind && i.key === key);
    assert.ok(it, `${kind} ${key}가 등록되지 않음`);
    return it;
  };
  // 그림자 과제만 새 버전이 생겼다(포인트 모델은 같으므로 같은 버전)
  assert.equal(pick(next, 'prompt', 'call.points').id, pick(main, 'prompt', 'call.points').id);
  assert.notEqual(pick(next, 'prompt', 'call.comprehend').id, pick(main, 'prompt', 'call.comprehend').id);

  // 관문(docs/design/05 6장)을 거친 것으로 친다: 평가 기록 → 상태 → 경로. 같은 DB의 다른 시험이 먼저 등록하면
  // 이 버전이 그 과제의 첫 버전이 아닐 수 있으므로 첫 출시 예외에 기대지 않고 세 관문을 모두 통과시킨다.
  const tasks = ['call.comprehend', 'call.scan_fallback', 'call.gate_b_fallback', 'call.points'];
  const active = tasks.map((k) => pick(main, 'prompt', k).id!);
  const shadow = pick(next, 'prompt', 'call.comprehend').id!;
  await adminExec(
    env,
    `insert into platform.eval_run (prompt_version_id, stage, metrics, passed)
     select v, g, '{"n": 50}'::jsonb, true from unnest($1::uuid[]) v, unnest(array['gold', 'shadow', 'canary']) g
     union all select $2::uuid, 'gold', '{"n": 50}'::jsonb, true`,
    [active, shadow],
  );
  await adminExec(env, `update platform.prompt_version set status = 'active' where id = any($1::uuid[])`, [active]);
  await adminExec(env, `update platform.prompt_version set status = 'shadow' where id = $1`, [shadow]);
  for (const [k, v] of tasks.map((k, n) => [k, active[n]!] as const)) {
    await adminExec(env, `insert into platform.prompt_route (task_key, channel, lane, prompt_version_id) values ($1, 'standard', 'active', $2)`, [k, v]);
  }
  await adminExec(env, `insert into platform.prompt_route (task_key, channel, lane, prompt_version_id) values ('call.comprehend', 'standard', 'shadow', $1)`, [shadow]);
  const sets = [pick(main, 'question_set', 'call.scan').id!, pick(main, 'question_set', 'call.gate_b').id!];
  await adminExec(env, `update platform.question_set set status = 'active' where id = any($1::uuid[])`, [sets]);
  await adminExec(env, `update platform.question_set set status = 'shadow' where id = $1`, [pick(next, 'question_set', 'call.scan').id]);
  await adminExec(
    env,
    `update platform.question_def d set status = 'active' from platform.question_set_member m
     where m.set_id = any($1::uuid[]) and d.key = m.question_key and d.version = m.question_version and d.status <> 'active'`,
    [sets],
  );
  await adminExec(env, `update platform.industry_pack set status = 'active' where key = 'general' and version = $1`, [pick(main, 'pack', 'general').version]);
}

// 시나리오 i의 문의, 연락처(이름·번호는 시험 키로 봉인), 통화, 녹음
async function seedScenario(i: number, opts: { connected: boolean; talkSeconds: number }): Promise<void> {
  if (env === null) return;
  await adminExec(env, 'insert into core.contact (tenant_id, id, name_enc, phone_enc) values ($1, $2, $3, $4)', [
    T,
    contact(i),
    cipher.sealText(T, 'contact.name', NAME),
    cipher.sealText(T, 'contact.phone', PHONE),
  ]);
  await adminExec(
    env,
    `insert into core.lead (tenant_id, id, contact_id, status, assigned_membership_id, assigned_at, received_at)
     values ($1, $2, $3, 'assigned', $4, '2026-12-08 09:00+09', '2026-12-08 08:55+09')`,
    [T, lead(i), contact(i), REP],
  );
  await adminExec(
    env,
    `insert into core.call (tenant_id, id, lead_id, membership_id, started_at, ended_at, talk_seconds, connected, capture_status)
     values ($1, $2, $3, $4, '2026-12-08 10:20+09', '2026-12-08 10:25+09', $5, $6, 'uploaded')`,
    [T, call(i), lead(i), REP, opts.talkSeconds, opts.connected],
  );
  const body = Buffer.from(`audio:${i}`);
  await adminExec(
    env,
    `insert into core.recording_upload (tenant_id, id, call_id, lead_id, object_key, bytes, sha256, status, uploaded_at, delete_after)
     values ($1, $2, $3, $4, $5, $6, sha256($7), 'uploaded', now(), now() + interval '1 day')`,
    [T, upload(i), call(i), lead(i), objectKey(i), body.length, body],
  );
  audio.objects.set(objectKey(i), body);
}

before(async () => {
  if (env === null) return;
  db = testDatabase(env);
  models = new FakeModelClient(respond);
  judge = new FakeJudge(judgeRespond);
  audio = new MemoryAudio();
  transcriber = new ScriptedTranscriber();
  deps = { db, models, batches: { fake: models }, judge, transcriber, audio, cipher, clock: () => NOW };
  await seedRegistry();
  await adminExec(env, SEED_SQL);
  for (const i of [1, 2, 3, 6]) await seedScenario(i, { connected: true, talkSeconds: 300 });
  await seedScenario(4, { connected: true, talkSeconds: 20 });
  await seedScenario(5, { connected: false, talkSeconds: 0 });
  await adminExec(env, `insert into core.contact (tenant_id, id) values ($1, $2)`, [T2, id(0xc99)]);
  await adminExec(env, `insert into core.lead (tenant_id, id, contact_id, status) values ($1, $2, $3, 'new')`, [T2, id(0x199), id(0xc99)]);
  await adminExec(env, `insert into core.call (tenant_id, id, lead_id, membership_id, started_at, connected, talk_seconds) values ($1, $2, $3, $4, now(), true, 300)`, [
    T2,
    id(0x299),
    id(0x199),
    id(0xa3),
  ]);
});
after(async () => {
  await db?.close();
});

const q = <R extends Record<string, unknown>>(sql: string, values: readonly unknown[] = []) => adminQuery<R>(env!, sql, values);
const callsFor = (taskKey: string) => models.calls.filter((c) => c.taskKey === taskKey);

// ── 시험 ─────────────────────────────────────────────────────────────────────
test('통화 한 건: 녹음 → 가린 전사 → 이해·훑기 → 대조 → 재통화 권장 → 짚을 포인트(실시간) → 다음 차수 브리프', { skip }, async () => {
  const r = await processCall(deps, T, call(1));
  assert.equal(r.status, 'done', `상태 ${r.status} ${r.note}`);
  assert.ok(r.briefId);
  assert.ok(r.costUsd > 0);

  // 가림: 이름과 번호는 모델과 판단 모델에 가지 않는다. 전사 본문에도 없다.
  const sent = JSON.stringify(models.calls.map((c) => c.params)) + JSON.stringify(judge.calls);
  assert.ok(!sent.includes(NAME) && !sent.includes(PHONE) && !sent.includes('0000-1234'), '개인정보가 모델 요청에 들어감');
  assert.ok(sent.includes('[이름]') && sent.includes('[전화]'));
  const [tr] = await q<{ body_enc: Buffer; segment_count: number; redaction_summary: Record<string, number>; metrics: Record<string, number> }>(
    'select body_enc, segment_count, redaction_summary, metrics from core.transcript where call_id = $1 and is_current',
    [call(1)],
  );
  assert.ok(tr);
  assert.ok(!tr.body_enc.toString('latin1').includes('0000'), '전사 본문이 봉인되지 않음');
  const body = gunzipSync(cipher.open(T, 'transcript.body', tr.body_enc)).toString('utf8');
  assert.ok(!body.includes(NAME) && !body.includes(PHONE));
  assert.equal(tr.segment_count, 14);
  assert.equal(tr.redaction_summary['name'], 1);
  assert.equal(tr.redaction_summary['phone'], 1);
  assert.equal(tr.metrics['customer_segments'], 7);

  // 음성: 전사본을 저장한 뒤 지우고 지운 기록을 남긴다.
  assert.ok(!audio.objects.has(objectKey(1)));
  const [up] = await q<{ status: string; deleted_at: Date | null; delete_verified_at: Date | null }>(
    'select status, deleted_at, delete_verified_at from core.recording_upload where id = $1',
    [upload(1)],
  );
  assert.equal(up?.status, 'deleted');
  assert.ok(up?.deleted_at && up.delete_verified_at);

  // 이해: 근거가 실재하는 사실만, 모르는 키와 개념은 버리고 센다. 그림자는 현재 판이 아니다.
  const analyses = await q<{ mode: string; is_current: boolean; facts: Array<{ key: string; value: unknown }>; drop_counts: { code?: Record<string, number> }; callback_slot: unknown }>(
    'select mode, is_current, facts, drop_counts, callback_slot from ai.call_analysis where call_id = $1 order by mode',
    [call(1)],
  );
  const active = analyses.find((a) => a.mode === 'active');
  const shadow = analyses.find((a) => a.mode === 'shadow');
  assert.ok(active?.is_current && shadow && !shadow.is_current);
  assert.deepEqual(active.facts.map((f) => f.key).sort(), ['area_pyeong', 'budget', 'scope']);
  assert.equal(active.facts.find((f) => f.key === 'budget')?.value, 30000000);
  assert.equal(active.drop_counts.code?.['unknown_fact'], 1);
  assert.equal(active.drop_counts.code?.['unknown_concept'], 1);
  assert.ok(active.callback_slot);

  // 훑기: 판단 모델이 답했고, 그림자 묶음도 따로 남았다.
  const passes = await q<{ mode: string; source: string; model_version: string; is_current: boolean }>(
    'select mode, source, model_version, is_current from ai.judge_pass where call_id = $1 order by mode',
    [call(1)],
  );
  assert.deepEqual(
    passes.map((p) => [p.mode, p.source, p.model_version, p.is_current]),
    [
      ['active', 'jev', 'fake-jev-v1', true],
      ['shadow', 'jev', 'fake-jev-v2', false],
    ],
  );
  // 판단 질문은 등록한 영어 지시문에 고객사의 개념과 플레이북 항목을 채운 것이다. 설명이 빈 개념은 꼬리 기호가 없고,
  // 여러 줄의 항목 설명은 한 줄로 펴진다.
  const scanQs = judge.calls.find((c) => c.taskKey === 'call.scan')!.questions;
  assert.equal(scanQs.length, 5 + 2 + 3);
  assert.ok(scanQs.every((x) => !/[—–-]\s*$/.test(x.text) && !x.text.includes('\n')));
  assert.ok(scanQs.some((x) => x.param === 'value_frame' && x.text.endsWith('자재 등급 비교')));
  assert.ok(scanQs.some((x) => x.param === 'price' && x.text.includes('자재 등급과 공사 기간')));

  // 대조: 관찰, 확인 카드(최대 2장, 애매한 구매 의사 > 재통화 시점), 라벨과 차수
  const obs = await q<{ key: string; source: string }>(
    `select c.key, o.source from ai.observation o join kb.concept c on c.id = o.concept_id where o.call_id = $1 and o.is_current order by c.key`,
    [call(1)],
  );
  assert.deepEqual(obs.map((o) => o.key), ['price_objection', 'value_frame']);
  const cards = await q<{ rank: number; kind: string; item_key: string }>(
    'select rank, kind, item_key from ai.confirmation_card where call_id = $1 order by rank',
    [call(1)],
  );
  assert.deepEqual(
    cards.map((c) => [c.rank, c.kind, c.item_key]),
    [
      [1, 'decision', 'purchase_intent'],
      [2, 'callback_time', 'callback'],
    ],
  );
  const [k] = await q<{ conversation_class: string; outcome: string; outcome_source: string; round_no: number; capture_status: string }>(
    'select conversation_class, outcome, outcome_source, round_no, capture_status from core.call where id = $1',
    [call(1)],
  );
  assert.deepEqual(k, { conversation_class: 'conversation', outcome: 'callback_requested', outcome_source: 'jev', round_no: 1, capture_status: 'analyzed' });
  const [l] = await q<{ status: string; round_count: number }>('select status, round_count from core.lead where id = $1', [lead(1)]);
  assert.deepEqual(l, { status: 'in_progress', round_count: 1 });

  // 계획: 고객이 말한 시간(오늘 16시)이 첫 후보. 같은 날이라 포인트는 실시간.
  const [fu] = await q<{ round_no: number; recommended_from: Date; basis: string }>(
    `select round_no, recommended_from, recommendation ->> 'basis' as basis from core.follow_up where lead_id = $1 and status = 'recommended'`,
    [lead(1)],
  );
  assert.equal(fu?.round_no, 2);
  assert.equal(fu?.basis, 'customer_request');
  // "4시쯤"은 16시 앞뒤 15분 창이다(core.resolve_slot).
  assert.equal(fu?.recommended_from.toISOString(), '2026-12-08T06:45:00.000Z');
  const [plan] = await q<{ output: { lane: string; control: boolean; for_round: number } }>(
    `select output from ai.decision where kind = 'points.plan' and call_id = $1`,
    [call(1)],
  );
  assert.equal(plan?.output.lane, 'realtime');
  assert.equal(plan?.output.control, false);
  assert.equal(plan?.output.for_round, 2);

  // 짚을 포인트: 근거 없는 것은 버리고 2개. 화법 번호는 승인 화법의 항목으로 바뀐다. 실시간 차선.
  const [np] = await q<{
    id: string;
    lane: string;
    model_version: string;
    obstacle: { text: string; evidence: unknown[] } | null;
    points: Array<{ title: string; track: { key: string; title: string } | null; evidence: unknown[] }>;
    avoid: { text: string } | null;
    drop_counts: Record<string, number>;
  }>(`select id, lane, model_version, obstacle, points, avoid, drop_counts from ai.next_point where call_id = $1 and is_current and mode = 'active'`, [call(1)]);
  assert.equal(np?.lane, 'realtime');
  assert.equal(np?.model_version, 'fake-opus-v1');
  assert.deepEqual(np?.points.map((p) => [p.title, p.track]), [
    ['자재 비교표 확인', null],
    ['가격 차이의 이유', { key: 'price', title: '가격 응대' }],
  ]);
  assert.ok(np?.points.every((p) => p.evidence.length > 0));
  assert.equal(np?.obstacle?.text, '다른 곳 견적이 더 싸다고 느낌');
  assert.equal(np?.avoid?.text, '먼저 값을 깎아 주겠다고 하지 않기');
  assert.deepEqual(np?.drop_counts, { no_evidence: 1 });
  // 포인트 요청은 실제 프롬프트(등록한 버전의 글)를 앞부분에 싣고, 화법 목록에 승인 화법이 번호로 있다
  const ptsReq = callsFor('call.points').at(-1)!;
  assert.ok(ptsReq.params.system[0]!.text.includes('짚을 포인트'));
  assert.match(String(ptsReq.params.messages[0]!.content), /^1\|price_objection\|가격 응대\|/m);

  // 브리프: 2차, 상황·사실·걸림돌·약속 칸은 출처를 갖고, 포인트와 놓친 것(가격 응대)이 들어간다.
  const [brief] = await q<{
    round_no: number;
    kind: string;
    control_arm: boolean;
    points_id: string | null;
    content: {
      cells: Array<{ slot: string; text: string; src: unknown[] }>;
      focus: { next_point_id: string; obstacle: { text: string } | null; points: Array<{ title: string; track: unknown }>; avoid: { text: string } | null } | null;
      coaching: { missed: { text: string } | null; strength: { text: string } | null };
    };
  }>(
    'select round_no, kind, control_arm, points_id, content from ai.brief where id = $1',
    [r.briefId],
  );
  assert.equal(brief?.round_no, 2);
  assert.equal(brief?.kind, 'followup');
  assert.equal(brief?.control_arm, false);
  assert.equal(brief?.points_id, np?.id);
  assert.equal(brief?.content.focus?.next_point_id, np?.id);
  assert.deepEqual(brief?.content.focus?.points.map((p) => p.title), ['자재 비교표 확인', '가격 차이의 이유']);
  assert.equal(brief?.content.focus?.obstacle?.text, np?.obstacle?.text);
  assert.equal(brief?.content.focus?.avoid?.text, np?.avoid?.text);
  assert.ok(brief?.content.cells.every((c) => c.src.length > 0));
  const slots = brief?.content.cells.map((c) => c.slot) ?? [];
  for (const s of ['situation', 'facts', 'obstacles', 'commitments']) assert.ok(slots.includes(s), `브리프에 ${s} 칸이 없음`);
  assert.equal(brief?.content.coaching.missed?.text, '놓친 것: 가격 응대');
  assert.ok(brief?.content.coaching.strength);

  // 모델 호출 기록: 전사 1, 이해 2(주+그림자), 판단 2(주+그림자), 포인트 1. 본문 없이 사용량과 원가만.
  const runs = await q<{ task_key: string; lane: string | null; status: string; cost_usd: string | null; request_hash: Buffer | null; stage_run_id: string | null }>(
    `select task_key, lane, status, cost_usd, request_hash, stage_run_id from ai.run where subject_id = $1 order by task_key, lane nulls first`,
    [call(1)],
  );
  assert.deepEqual(
    runs.map((x) => [x.task_key, x.lane]),
    [
      ['call.comprehend', 'active'],
      ['call.comprehend', 'shadow'],
      ['call.points', 'active'],
      ['call.scan', null],
      ['call.scan', 'shadow'],
      ['call.transcribe', null],
    ],
  );
  assert.ok(runs.every((x) => x.status === 'ok' && x.stage_run_id !== null));
  assert.ok(runs.filter((x) => x.task_key === 'call.comprehend' || x.task_key === 'call.points').every((x) => x.cost_usd !== null && x.request_hash?.length === 32));
});

test('같은 통화를 다시 처리하면 모델을 다시 부르지 않고 같은 브리프를 돌려준다', { skip }, async () => {
  const before = { models: models.calls.length, judge: judge.calls.length, stt: transcriber.calls };
  const [{ n: runsBefore }] = (await q<{ n: number }>('select count(*)::int as n from ai.run where subject_id = $1', [call(1)])) as [{ n: number }];
  const first = (await q<{ id: string }>('select id from ai.brief where lead_id = $1 and is_current', [lead(1)]))[0]?.id;
  const r = await processCall(deps, T, call(1));
  assert.equal(r.status, 'done');
  assert.deepEqual(models.calls.slice(before.models).map((c) => c.taskKey), []);
  assert.equal(r.costUsd, 0);
  assert.equal(r.briefId, first);
  assert.deepEqual({ models: models.calls.length, judge: judge.calls.length, stt: transcriber.calls }, before);
  const [{ n: runsAfter }] = (await q<{ n: number }>('select count(*)::int as n from ai.run where subject_id = $1', [call(1)])) as [{ n: number }];
  assert.equal(runsAfter, runsBefore);
  const [l] = await q<{ round_count: number }>('select round_count from core.lead where id = $1', [lead(1)]);
  assert.equal(l?.round_count, 1);
});

test('다음 통화가 내일이면 포인트는 배치로: 제출 → 수거 → 브리프 갱신. 캐시 앞부분은 통화가 달라도 같다', { skip }, async () => {
  const r = await processCall(deps, T, call(2));
  assert.equal(r.status, 'done', `상태 ${r.status} ${r.note}`);
  const [plan] = await q<{ output: { lane: string } }>(`select output from ai.decision where kind = 'points.plan' and call_id = $1`, [call(2)]);
  assert.equal(plan?.output.lane, 'batch');
  const [job] = await q<{ n: number }>(`select count(*)::int as n from platform.job where kind = 'points.batch_submit' and subject_id = $1 and status = 'queued'`, [T]);
  assert.equal(job?.n, 1);
  const before = (await q<{ points_id: string | null }>('select points_id from ai.brief where lead_id = $1 and is_current', [lead(2)]))[0];
  assert.equal(before?.points_id, null);

  // 같은 고객사, 같은 날, 같은 경로: 이해 과제의 앞부분(시스템 세 겹)이 바이트까지 같아 캐시를 읽는다.
  const comp = callsFor('call.comprehend').filter((c) => c.model === 'fake-haiku-v1');
  assert.equal(comp.length, 2);
  assert.equal(comp[0]!.prefix, comp[1]!.prefix);
  assert.equal(comp[1]!.cacheHit, true);
  assert.equal(comp[0]!.params.system.length, 3);
  assert.ok(comp[0]!.params.system.every((s) => s.cache_control.ttl === '1h'));
  // 바뀌는 것(전사)은 앞부분이 아니라 사용자 메시지에만 있다.
  assert.ok(!comp[0]!.prefix.includes('자재 비교표 같은 거') && !comp[0]!.prefix.includes('32평'));

  const pointsBefore = callsFor('call.points').length;
  const sub = await submitPointsBatch(deps, T);
  assert.deepEqual(sub, { submitted: 1, realtime: 0 });
  assert.equal(callsFor('call.points').length, pointsBefore + 1);
  assert.equal(callsFor('call.points').at(-1)?.realtime, false);
  // 같은 것을 다시 제출하지 않는다(열린 기록이 있다).
  assert.deepEqual(await submitPointsBatch(deps, T), { submitted: 0, realtime: 0 });

  const got = await collectPointsBatches(deps, T);
  assert.deepEqual(got, { collected: 1, pending: false });
  const [np] = await q<{ lane: string; points: unknown[] }>(`select lane, points from ai.next_point where call_id = $1 and is_current and mode = 'active'`, [call(2)]);
  assert.equal(np?.lane, 'batch');
  assert.equal(np?.points.length, 2);
  const [run] = await q<{ batch: boolean; status: string }>(`select batch, status from ai.run where subject_id = $1 and task_key = 'call.points'`, [call(2)]);
  assert.deepEqual(run, { batch: true, status: 'ok' });
  const [br] = await q<{ points_id: string | null }>('select points_id from ai.brief where lead_id = $1 and is_current', [lead(2)]);
  assert.ok(br?.points_id);
  const [mb] = await q<{ status: string }>('select status from ai.model_batch where tenant_id = $1', [T]);
  assert.equal(mb?.status, 'collected');
  // 다 받은 뒤에는 보낼 것이 없다.
  assert.deepEqual(await submitPointsBatch(deps, T), { submitted: 0, realtime: 0 });
});

test('판단 모델이 실패하면 같은 질문을 대체 과제로 묻고 출처를 llm으로 남긴다', { skip }, async () => {
  jevDown = true;
  try {
    const r = await processCall(deps, T, call(3));
    assert.equal(r.status, 'done', `상태 ${r.status} ${r.note}`);
  } finally {
    jevDown = false;
  }
  const passes = await q<{ mode: string; source: string; model_version: string }>('select mode, source, model_version from ai.judge_pass where call_id = $1', [call(3)]);
  assert.deepEqual(passes, [{ mode: 'active', source: 'llm', model_version: 'fake-haiku-v1' }]);
  const fb = callsFor('call.scan_fallback');
  assert.equal(fb.length, 1);
  // 대체 과제는 판단 모델이 받은 질문을 같은 순서, 같은 글로 받는다(번호로 답하고 없는 번호는 버린다)
  const sent = /<questions>\n([\s\S]*?)\n<\/questions>/.exec(String(fb[0]!.params.messages[0]!.content))?.[1]?.split('\n') ?? [];
  assert.deepEqual(sent.map((l) => l.replace(/^\d+\. /, '')), lastJudge!.questions.map((x) => x.text));
  assert.ok(fb[0]!.params.system[0]!.text.length > 200);
  const runs = await q<{ task_key: string; status: string; error_code: string | null }>(
    `select task_key, status, error_code from ai.run where subject_id = $1 and task_key in ('call.scan', 'call.scan_fallback') order by task_key`,
    [call(3)],
  );
  assert.deepEqual(runs, [
    { task_key: 'call.scan', status: 'error', error_code: 'http_503' },
    { task_key: 'call.scan_fallback', status: 'ok', error_code: null },
  ]);
  const [k] = await q<{ outcome: string; outcome_source: string }>('select outcome, outcome_source from core.call where id = $1', [call(3)]);
  assert.deepEqual(k, { outcome: 'callback_requested', outcome_source: 'llm' });
});

test('짧은 통화는 관문 B 질문 4개만 묻고, 대화가 아니면 차수·포인트·브리프가 없다', { skip }, async () => {
  const comprehendBefore = callsFor('call.comprehend').length;
  const r = await processCall(deps, T, call(4));
  assert.equal(r.status, 'done');
  assert.equal(r.note, 'class:brief');
  assert.equal(r.briefId, null);
  assert.equal(callsFor('call.comprehend').length, comprehendBefore);
  const last = judge.calls.at(-1)!;
  assert.equal(last.taskKey, 'call.gate_b');
  assert.deepEqual(last.questions.map((x) => x.key).sort(), ['callback_requested', 'conversation', 'dnc_requested', 'other_person']);
  const [k] = await q<{ conversation_class: string; round_no: number | null }>('select conversation_class, round_no from core.call where id = $1', [call(4)]);
  assert.deepEqual(k, { conversation_class: 'brief', round_no: null });
  const [n] = await q<{ n: number }>('select count(*)::int as n from ai.next_point where lead_id = $1', [lead(4)]);
  assert.equal(n?.n, 0);
  assert.ok(!audio.objects.has(objectKey(4)));
});

test('연결되지 않은 통화는 모델을 부르지 않고 시도로만 남으며, 녹음이 있으면 지운다', { skip }, async () => {
  const before = { models: models.calls.length, judge: judge.calls.length, stt: transcriber.calls };
  const r = await processCall(deps, T, call(5));
  assert.deepEqual([r.status, r.note], ['skipped', 'gate_a:not_connected']);
  assert.deepEqual({ models: models.calls.length, judge: judge.calls.length, stt: transcriber.calls }, before);
  const [k] = await q<{ conversation_class: string; round_no: number | null }>('select conversation_class, round_no from core.call where id = $1', [call(5)]);
  assert.deepEqual(k, { conversation_class: 'no_answer', round_no: null });
  assert.ok(!audio.objects.has(objectKey(5)));
  const [up] = await q<{ status: string }>('select status from core.recording_upload where id = $1', [upload(5)]);
  assert.equal(up?.status, 'deleted');
});

test('작업 큐: 워커가 일감을 집어 처리하고 끝낸다(디스패처 연결은 id만 본다)', { skip }, async () => {
  if (env === null) return;
  await db.withTenant({ tenantId: T, membershipId: null, role: 'system' }, (tx) => tx.query(`select app.enqueue_job('call.process', 'call', $1, now())`, [call(6)]));
  const queue = new JobQueue({ connectionString: env.dispatchUrl, worker: 'it-worker-1' });
  const events: Array<{ kind: string; status: string; code: string | null }> = [];
  try {
    const worker = new Worker(deps, queue, { kinds: ['call.process'], onEvent: (e) => events.push({ kind: e.kind, status: e.status, code: e.code }) });
    assert.equal(await worker.tick(), 1);
    assert.equal(await worker.tick(), 0);
  } finally {
    await queue.close();
  }
  assert.deepEqual(events, [{ kind: 'call.process', status: 'done', code: null }]);
  const [job] = await q<{ status: string }>(`select status from platform.job where kind = 'call.process' and subject_id = $1`, [call(6)]);
  assert.equal(job?.status, 'done');
  const [b] = await q<{ n: number }>('select count(*)::int as n from ai.brief where lead_id = $1 and round_no = 2', [lead(6)]);
  assert.equal(b?.n, 1);
});

test('다른 고객사의 통화는 이 고객사 컨텍스트에서 찾지 못한다', { skip }, async () => {
  const r = await processCall(deps, T, id(0x299));
  assert.deepEqual([r.status, r.note], ['skipped', 'call_not_found']);
});

test('토큰 예산: 이해 요청의 사용자 메시지는 전사와 카드 요약뿐이다', { skip }, async () => {
  const first = callsFor('call.comprehend')[0]!;
  const lines = toLines(MAIN.map((s) => ({ seq: s.seq, speaker: s.speaker, text: s.text })));
  // 전사 한 번 + 카드 요약(첫 통화라 비어 있음) + 구획 표시. 전사의 1.2배를 넘지 않는다.
  assert.ok(first.userTokens <= Math.ceil(estimateTokens(lines) * 1.2), `이해 요청 ${first.userTokens} 토큰`);
  const pts = callsFor('call.points')[0]!;
  assert.ok(pts.userTokens <= Math.ceil(estimateTokens(lines) * 2), `포인트 요청 ${pts.userTokens} 토큰`);
});
