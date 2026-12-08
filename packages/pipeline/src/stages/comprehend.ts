// 이해(Haiku 1회): 요약, 상황 한 줄, 사실, 약속, 재통화 희망, 개념 후보, 잘한 것. 근거는 발화 번호로 받는다.
// 받은 뒤 코드가 근거 번호를 구간으로 바꾸고 숫자·날짜를 원문과 맞춰 본다(domain.buildAnalysis). DB 트리거가 같은 규칙으로 한 번 더 거른다.
// 결과는 ai.call_analysis: 주 차선은 active(현재 분석), 그림자 차선은 shadow(비교에만).
import { ComprehendOutput, toApiSchema, type Segment } from '@sales-ai/contracts';
import { buildAnalysis, localDate, toLines, type AnalysisDrops, type AnalysisOut, type FactDef } from '@sales-ai/domain';
import type { ModelClient } from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import type { CallInfo, CardInfo } from '../read.ts';
import { cardDigest } from '../digest.ts';
import { okOutcome, skipOutcome, type Stage, type StageOutcome } from '../stage.ts';
import { callTask, routeGap, type Contract, type ResolvedTask } from '../tasks.ts';

export const COMPREHEND_TASK = 'call.comprehend';
export const COMPREHEND_SCHEMA = toApiSchema(ComprehendOutput);

export interface ComprehendInput {
  readonly call: CallInfo;
  readonly transcriptId: string;
  readonly segments: readonly Segment[];
  readonly card: CardInfo | null;
  readonly task: ResolvedTask;
  readonly conceptKeys: ReadonlySet<string>;
  readonly facts: readonly FactDef[];
}

interface Version {
  readonly analysis: AnalysisOut;
  readonly drops: AnalysisDrops;
  readonly promptVersionId: string;
  readonly runIndex: number;
}

export interface ComprehendRun extends Version {
  readonly shadows: readonly Version[];
}

// 다음 단계가 받는 것: 저장된 현재 분석(트리거가 거른 뒤).
export interface StoredAnalysis {
  readonly id: string;
  readonly analysis: AnalysisOut;
}

export function comprehendStage(deps: { models: ModelClient }): Stage<ComprehendInput, ComprehendRun, StoredAnalysis> {
  return {
    name: 'comprehend',
    version: 1,
    hashInput: (i) => ({
      transcript: i.transcriptId,
      card: i.card?.hash ?? null,
      task: i.task.fingerprint,
      concepts: [...i.conceptKeys].sort(),
      facts: i.facts.map((f) => `${f.key}:${f.dtype}`),
    }),
    async run(i): Promise<StageOutcome<ComprehendRun>> {
      const data = [
        { tag: 'transcript' as const, body: toLines(i.segments) },
        { tag: 'card' as const, body: cardDigest(i.card?.card ?? null) },
      ];
      const t = await callTask(deps.models, i.task, data, '', ComprehendOutput as Contract<ComprehendOutput>);
      const p = t.primary;
      if (p === null) return skipOutcome(`comprehend:${routeGap(i.task)}`, t.runs);
      if (p.value === null) {
        return p.retryable
          ? { status: 'failed', output: null, note: `comprehend:${p.failure}`, retryable: true, runs: t.runs }
          : { status: 'refused', output: null, note: `comprehend:${p.failure}`, retryable: false, runs: t.runs };
      }
      const index = (versionId: string, lane: string) =>
        t.runs.findIndex((r) => r.promptVersionId === versionId && r.lane === lane);
      const build = (value: ComprehendOutput, versionId: string, lane: string): Version => {
        const b = buildAnalysis({
          segments: i.segments,
          comprehend: value,
          conceptKeys: i.conceptKeys,
          facts: i.facts,
          callDate: localDate(i.call.startedAt.toISOString(), i.call.timeZone),
        });
        return { analysis: b.analysis, drops: b.dropped, promptVersionId: versionId, runIndex: index(versionId, lane) };
      };
      const shadows = t.shadows.flatMap((s) => (s.value ? [build(s.value, s.route.promptVersionId, s.route.lane)] : []));
      return okOutcome({ ...build(p.value, p.route.promptVersionId, p.route.lane), shadows }, t.runs);
    },
    async persist(tx, i, out, meta) {
      await tx.query('update ai.call_analysis set is_current = false where call_id = $1 and is_current', [meta.callId]);
      const id = await insertAnalysis(tx, i, out, 'active', meta.runIds[out.runIndex] ?? null);
      for (const s of out.shadows) await insertAnalysis(tx, i, s, 'shadow', meta.runIds[s.runIndex] ?? null);
      await tx.query(`update core.call set capture_status = 'analyzed' where id = $1`, [meta.callId]);
      return id;
    },
    load: (tx, ref) => loadAnalysis(tx, ref),
  };
}

async function insertAnalysis(tx: Tx, i: ComprehendInput, v: Version, mode: 'active' | 'shadow', runId: string | null): Promise<string> {
  const a = v.analysis;
  const r = await tx.query<{ id: string }>(
    `insert into ai.call_analysis (tenant_id, call_id, lead_id, transcript_id, is_current, mode, prompt_version_id, run_id, summary,
                                   facts, commitments, callback_slot, situation, strength, concept_candidates, drop_counts)
     values (app.tenant_id(), $1, $2, $3, $4 = 'active', $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14)
     returning id`,
    [
      i.call.id,
      i.call.leadId,
      i.transcriptId,
      mode,
      v.promptVersionId,
      runId,
      a.summary,
      JSON.stringify(a.facts),
      JSON.stringify(a.commitments),
      a.callbackSlot ? JSON.stringify(a.callbackSlot) : null,
      a.situation ? JSON.stringify(a.situation) : null,
      a.strength ? JSON.stringify(a.strength) : null,
      JSON.stringify(a.conceptCandidates),
      JSON.stringify({ code: v.drops }),
    ],
  );
  return r.rows[0]!.id;
}

export async function loadAnalysis(tx: Tx, id: string | null): Promise<StoredAnalysis> {
  const r = await tx.query<{
    summary: string;
    facts: AnalysisOut['facts'];
    commitments: AnalysisOut['commitments'];
    callback_slot: AnalysisOut['callbackSlot'];
    situation: AnalysisOut['situation'];
    strength: AnalysisOut['strength'];
    concept_candidates: AnalysisOut['conceptCandidates'];
  }>(
    `select summary, facts, commitments, callback_slot, situation, strength, concept_candidates
     from ai.call_analysis where id = $1`,
    [id],
  );
  const x = r.rows[0];
  if (!x || id === null) throw new Error('통화 분석이 없음');
  return {
    id,
    analysis: {
      summary: x.summary,
      situation: x.situation,
      strength: x.strength,
      facts: x.facts,
      commitments: x.commitments,
      callbackSlot: x.callback_slot,
      conceptCandidates: x.concept_candidates,
    },
  };
}
