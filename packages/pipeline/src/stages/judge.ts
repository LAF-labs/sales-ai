// 판단 단계 두 개: 관문 B(짧은 통화의 질문 4개)와 전체 훑기(결정 항목 5개 + 개념마다 + 플레이북 항목마다).
// 판단 모델(Jev)을 먼저 부르고, 실패하면 같은 질문을 대체 과제(Haiku)로 묻는다. 대체도 없거나 거절하면 건너뛴다
// (대조 단계는 이해 결과만으로 돈다). 결과는 ai.judge_pass 한 줄(묶음 id가 질문 버전과 모델을 외래키로 남긴다).
// 대체 과제는 판단 모델과 똑같이 펼친 질문을 <questions>에 번호로 받는다. 질문 묶음이 바뀌어도 대체 프롬프트는 그대로다.
import { JudgeFallbackOutput, type GateBOutput, type ScanOutput, toApiSchema } from '@sales-ai/contracts';
import { toLines } from '@sales-ai/domain';
import type { JudgeAnswer, JudgeClient, JudgeQuestion, JudgeResult, ModelClient } from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import { createHash } from 'node:crypto';
import type { CallInfo, ConceptInfo, PlaybookItem, QuestionSetInfo } from '../read.ts';
import { okOutcome, skipOutcome, type RunRecord, type Stage, type StageOutcome } from '../stage.ts';
import { callTask, routeGap, type Contract, type ResolvedTask } from '../tasks.ts';
import type { Segment } from '@sales-ai/contracts';

export type JudgeKind = 'gate_b' | 'scan';

const SPEC = {
  gate_b: { taskKey: 'call.gate_b', fallbackTask: 'call.gate_b_fallback', setKey: 'call.gate_b' },
  scan: { taskKey: 'call.scan', fallbackTask: 'call.scan_fallback', setKey: 'call.scan' },
} as const;

export const JUDGE_FALLBACK_SCHEMA = toApiSchema(JudgeFallbackOutput);
export const judgeSetKey = (k: JudgeKind) => SPEC[k].setKey;
export const judgeFallbackTask = (k: JudgeKind) => SPEC[k].fallbackTask;

export interface JudgeInput {
  readonly call: CallInfo;
  readonly transcriptId: string;
  readonly segments: readonly Segment[];
  readonly sets: { readonly active: QuestionSetInfo | null; readonly shadow: QuestionSetInfo | null };
  readonly concepts: readonly ConceptInfo[];
  readonly playbook: { readonly versionId: string; readonly items: readonly PlaybookItem[] } | null;
  readonly fallback: ResolvedTask;
}

export interface JudgeOut {
  readonly setId: string;
  readonly source: 'jev' | 'llm';
  readonly model: string;
  readonly answers: readonly JudgeAnswer[];
}

export interface JudgeRun extends JudgeOut {
  readonly runIndex: number; // 답한 호출의 ai.run 줄 위치
  readonly shadow: { readonly setId: string; readonly model: string; readonly answers: readonly JudgeAnswer[]; readonly runIndex: number } | null;
}

// 다음 단계가 받는 것: 저장된 판단 문서.
export interface StoredJudge {
  readonly id: string;
  readonly value: JudgeOut;
}

// 묶음의 질문을 펼친다. 틀 질문은 항목마다 한 번(지시문의 {label}, {description}을 채운다). 순서는 고정이다(키, 항목 id 순).
export function expandQuestions(
  set: QuestionSetInfo,
  concepts: readonly ConceptInfo[],
  playbook: { readonly items: readonly PlaybookItem[] } | null,
): JudgeQuestion[] {
  // 설명이 빈 항목은 "이름 — " 꼬리를 남기지 않는다(질문 글이 같아야 Jev 캐시와 입력 해시가 흔들리지 않는다).
  const fill = (t: string, label: string, description: string) =>
    t.replaceAll('{label}', label).replaceAll('{description}', description).replace(/\s+[—–-]\s*$/u, '').trim();
  return set.questions.flatMap((q) => {
    if (q.paramKind === 'concept') {
      return concepts.map((c) => ({ key: q.key, version: q.version, param: c.key, text: fill(q.instructions, c.label, c.description) }));
    }
    if (q.paramKind === 'playbook_item') {
      return (playbook?.items ?? []).map((i) => ({ key: q.key, version: q.version, param: i.key, text: fill(q.instructions, i.title, i.body) }));
    }
    return [{ key: q.key, version: q.version, param: '', text: q.instructions }];
  });
}

// ai.judge_pass.results 형식: {"<질문>": {"p": x}, "<틀 질문>": {"<항목>": {"p": x}}}
export function toResults(answers: readonly JudgeAnswer[]): Record<string, unknown> {
  const out: Record<string, Record<string, unknown>> = {};
  for (const a of [...answers].sort((x, y) => (x.key + '|' + x.param < y.key + '|' + y.param ? -1 : 1))) {
    if (a.param === '') out[a.key] = { p: a.p };
    else (out[a.key] ??= {})[a.param] = { p: a.p };
  }
  return out;
}

export function fromResults(results: Record<string, unknown>): JudgeAnswer[] {
  const out: JudgeAnswer[] = [];
  for (const [key, v] of Object.entries(results)) {
    const o = v as Record<string, unknown>;
    if (typeof o['p'] === 'number') out.push({ key, param: '', p: o['p'] });
    else for (const [param, w] of Object.entries(o)) if (typeof (w as { p?: unknown }).p === 'number') out.push({ key, param, p: (w as { p: number }).p });
  }
  return out;
}

// 대조 단계가 읽는 형태로 바꾼다. 개념 틀 질문의 답은 concepts로, 나머지 고정 질문은 questions로.
export function toScanOutput(answers: readonly JudgeAnswer[], set: QuestionSetInfo | null): ScanOutput {
  const conceptKeys = new Set((set?.questions ?? []).filter((q) => q.paramKind === 'concept').map((q) => q.key));
  return {
    questions: answers.filter((a) => a.param === '').map((a) => ({ key: a.key, p: a.p })),
    concepts: answers.filter((a) => a.param !== '' && conceptKeys.has(a.key)).map((a) => ({ key: a.param, p: a.p })),
  };
}

export function toGateBOutput(answers: readonly JudgeAnswer[]): GateBOutput {
  const keys = new Set<string>(['conversation', 'callback_requested', 'dnc_requested', 'other_person']);
  return { questions: answers.filter((a) => a.param === '' && keys.has(a.key)).map((a) => ({ key: a.key as GateBOutput['questions'][number]['key'], p: a.p })) };
}

function judgeRun(taskKey: string, model: string, r: JudgeResult): RunRecord {
  return {
    taskKey,
    provider: 'jev',
    model: r.model ?? model,
    promptVersionId: null,
    lane: null,
    status: r.ok ? 'ok' : 'error',
    errorCode: r.ok ? null : r.code,
    effort: null,
    stopReason: null,
    refusalCategory: null,
    usage: r.usage,
    audioSeconds: null,
    costUsd: null, // 판단 모델 단가는 계약 뒤 단가표에 넣는다
    latencyMs: r.latencyMs,
    batch: false,
    requestHash: null,
  };
}

// 대체 과제에 보내는 질문 목록: 한 줄에 하나, 1부터 번호. 판단 모델이 받는 지시문과 같은 글이다.
export function questionsDigest(qs: readonly JudgeQuestion[]): string {
  return qs.map((q, n) => `${n + 1}. ${q.text.replace(/\s+/g, ' ').trim()}`).join('\n');
}

// 대체 과제의 답(번호별 확률)을 판단 모델의 답 형태로 바꾼다. 없는 번호와 겹친 번호(뒤의 것)는 버린다.
export function fallbackAnswers(value: JudgeFallbackOutput, qs: readonly JudgeQuestion[]): JudgeAnswer[] {
  const seen = new Set<number>();
  const out: JudgeAnswer[] = [];
  for (const a of value.answers) {
    const q = qs[a.q - 1];
    if (!q || seen.has(a.q)) continue;
    seen.add(a.q);
    out.push({ key: q.key, param: q.param, p: a.p });
  }
  return out;
}

const questionsHash = (qs: readonly JudgeQuestion[]) =>
  createHash('sha256').update(JSON.stringify(qs.map((q) => [q.key, q.version, q.param, q.text]))).digest('hex');

export function judgeStage(kind: JudgeKind, deps: { judge: JudgeClient; models: ModelClient }): Stage<JudgeInput, JudgeRun, StoredJudge> {
  const spec = SPEC[kind];
  return {
    name: kind,
    version: 1,
    hashInput: (i) => ({
      transcript: i.transcriptId,
      set: i.sets.active?.id ?? null,
      shadow: i.sets.shadow?.id ?? null,
      questions: i.sets.active ? questionsHash(expandQuestions(i.sets.active, i.concepts, i.playbook)) : null,
      fallback: i.fallback.fingerprint,
    }),
    async run(i): Promise<StageOutcome<JudgeRun>> {
      const set = i.sets.active;
      if (!set) return skipOutcome(`${kind}:no_question_set`);
      const transcript = toLines(i.segments);
      const questions = expandQuestions(set, i.concepts, i.playbook);
      const runs: RunRecord[] = [];
      const jr = await deps.judge.judge({ taskKey: spec.taskKey, model: set.model, questions, transcript });
      runs.push(judgeRun(spec.taskKey, set.model, jr));

      let main: { source: 'jev' | 'llm'; model: string; answers: readonly JudgeAnswer[]; runIndex: number } | null = null;
      if (jr.ok) {
        main = { source: 'jev', model: jr.model, answers: jr.answers, runIndex: 0 };
      } else {
        const data = [
          { tag: 'transcript' as const, body: transcript },
          { tag: 'questions' as const, body: questionsDigest(questions) },
        ];
        const fb = await callTask(deps.models, i.fallback, data, '', JudgeFallbackOutput as Contract<JudgeFallbackOutput>, { shadows: false });
        runs.push(...fb.runs);
        const p = fb.primary;
        if (p === null) return skipOutcome(`${kind}:fallback_${routeGap(i.fallback)}`, runs);
        if (p.value === null) {
          if (p.retryable) return { status: 'failed', output: null, note: `${kind}:${p.failure}`, retryable: true, runs };
          return { status: p.result.ok ? 'skipped' : 'refused', output: null, note: `${kind}:${p.failure}`, retryable: false, runs };
        }
        main = { source: 'llm', model: p.result.model ?? p.route.model, answers: fallbackAnswers(p.value, questions), runIndex: 1 };
      }

      // Jev 그림자 묶음: 주 묶음이 Jev로 답했을 때만 같은 전사본에 한 번 더 묻는다(대체 과제의 그림자는 돌리지 않는다).
      let shadow: JudgeRun['shadow'] = null;
      const sset = i.sets.shadow;
      if (sset && main.source === 'jev') {
        const sr = await deps.judge.judge({ taskKey: spec.taskKey, model: sset.model, questions: expandQuestions(sset, i.concepts, i.playbook), transcript });
        runs.push({ ...judgeRun(spec.taskKey, sset.model, sr), lane: 'shadow' });
        if (sr.ok) shadow = { setId: sset.id, model: sr.model, answers: sr.answers, runIndex: runs.length - 1 };
      }
      return okOutcome({ setId: set.id, ...main, shadow }, runs);
    },
    async persist(tx, i, out, meta) {
      await tx.query(`update ai.judge_pass set is_current = false where call_id = $1 and is_current and mode = 'active'`, [meta.callId]);
      const id = await insertPass(tx, i, out.setId, 'active', out.source, out.model, out.answers, meta.runIds[out.runIndex] ?? null);
      if (out.shadow) await insertPass(tx, i, out.shadow.setId, 'shadow', 'jev', out.shadow.model, out.shadow.answers, meta.runIds[out.shadow.runIndex] ?? null);
      return id;
    },
    load: (tx, ref) => loadPass(tx, ref),
  };
}

async function insertPass(
  tx: Tx,
  i: JudgeInput,
  setId: string,
  mode: 'active' | 'shadow',
  source: 'jev' | 'llm',
  model: string,
  answers: readonly JudgeAnswer[],
  runId: string | null,
): Promise<string> {
  const r = await tx.query<{ id: string }>(
    `insert into ai.judge_pass (tenant_id, call_id, lead_id, transcript_id, question_set_id, mode, source, model_version, results, run_id, is_current)
     values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $5 = 'active')
     returning id`,
    [i.call.id, i.call.leadId, i.transcriptId, setId, mode, source, model, JSON.stringify(toResults(answers)), runId],
  );
  return r.rows[0]!.id;
}

async function loadPass(tx: Tx, id: string | null): Promise<StoredJudge> {
  const r = await tx.query<{ question_set_id: string; source: 'jev' | 'llm'; model_version: string; results: Record<string, unknown> }>(
    'select question_set_id, source, model_version, results from ai.judge_pass where id = $1',
    [id],
  );
  const x = r.rows[0];
  if (!x || id === null) throw new Error('판단 문서가 없음');
  return { id, value: { setId: x.question_set_id, source: x.source, model: x.model_version, answers: fromResults(x.results) } };
}
