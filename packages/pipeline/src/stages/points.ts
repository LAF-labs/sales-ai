// 짚을 포인트(Opus 등급): 다음 통화에서 짚을 것 1~3개와 근거 발화. 포인트는 시점, 순위, 배정을 바꾸지 못한다.
// 다음 통화가 오늘이면 실시간(이 단계), 내일 이후면 배치(points-batch.ts)가 같은 요청을 만든다.
// 근거가 실재하지 않는 포인트, 넘치는 포인트는 저장할 때 DB 트리거가 버린다(150_brief_points.sql).
import { PointsOutput, toApiSchema, type Segment } from '@sales-ai/contracts';
import { evToRanges, toLines } from '@sales-ai/domain';
import type { DataSection, ModelClient } from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import { cardDigest } from '../digest.ts';
import type { CallInfo, CardInfo } from '../read.ts';
import { okOutcome, skipOutcome, type Stage, type StageOutcome } from '../stage.ts';
import { callTask, type Attempt, type Contract, type ResolvedTask } from '../tasks.ts';
import { tracksDigest, type TrackInfo } from '../tracks.ts';
import type { StoredPlan } from './plan.ts';

export const POINTS_TASK = 'call.points';
export const POINTS_SCHEMA = toApiSchema(PointsOutput);

export interface PointsInput {
  readonly call: CallInfo;
  readonly transcriptId: string;
  readonly segments: readonly Segment[];
  readonly card: CardInfo | null;
  readonly plan: StoredPlan;
  readonly tracks: readonly TrackInfo[];
  readonly task: ResolvedTask;
}

export interface PointItem {
  readonly title: string;
  readonly why: string;
  readonly opener: string;
  readonly concept_key: string | null;
  readonly evidence: Array<{ from_seq: number; to_seq: number }>;
}

interface Version {
  readonly points: PointItem[];
  readonly promptVersionId: string;
  readonly model: string;
  readonly runIndex: number;
}

export interface PointsRun extends Version {
  readonly lane: 'realtime' | 'batch';
  readonly shadows: readonly Version[];
}

export interface StoredPoints {
  readonly id: string;
  readonly forRound: number;
  readonly points: PointItem[];
}

const WEEKDAY = ['일', '월', '화', '수', '목', '금', '토'];

// 다음 통화의 때는 고객사 시간대로 적는다(모델이 날짜를 계산하지 않게 이미 정한 값만 준다).
function planDigest(plan: StoredPlan, timeZone: string): string {
  const lines = [`next_round: ${plan.forRound}`];
  if (plan.nextCallAt) {
    const d = new Date(plan.nextCallAt);
    const f = new Intl.DateTimeFormat('en-CA', { timeZone, year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hour12: false });
    const wd = new Intl.DateTimeFormat('en-US', { timeZone, weekday: 'short' }).format(d);
    const idx = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'].indexOf(wd);
    lines.push(`next_call: ${f.format(d).replace(',', '')} (${WEEKDAY[idx] ?? ''})`);
  }
  if (plan.recommendation) lines.push(`basis: ${plan.recommendation.basis}`);
  return lines.join('\n');
}

// 실시간과 배치가 같은 요청을 만든다(같은 입력이면 같은 바이트).
export function pointsData(i: PointsInput): DataSection[] {
  return [
    { tag: 'transcript', body: toLines(i.segments) },
    { tag: 'card', body: cardDigest(i.card?.card ?? null) },
    { tag: 'plan', body: planDigest(i.plan, i.call.timeZone) },
    { tag: 'tracks', body: tracksDigest(i.tracks) },
  ];
}

export function toPointItems(out: PointsOutput, segmentCount: number): PointItem[] {
  return out.points.map((p) => ({
    title: p.title,
    why: p.why,
    opener: p.opener,
    concept_key: p.concept_key,
    evidence: evToRanges(p.ev, segmentCount) ?? [],
  }));
}

export function pointsVersion(a: Attempt<PointsOutput>, segmentCount: number, runIndex: number): Version | null {
  if (a.value === null) return null;
  return { points: toPointItems(a.value, segmentCount), promptVersionId: a.route.promptVersionId, model: a.result.model ?? a.route.model, runIndex };
}

export function pointsStage(deps: { models: ModelClient }, lane: 'realtime' | 'batch' = 'realtime'): Stage<PointsInput, PointsRun, StoredPoints> {
  return {
    name: 'points',
    version: 1,
    hashInput: (i) => ({
      transcript: i.transcriptId,
      card: i.card?.hash ?? null,
      plan: i.plan.planDecisionId,
      tracks: i.tracks.map((t) => [t.playbookVersionId, t.obstacleKey, t.label, t.statId]),
      task: i.task.fingerprint,
    }),
    async run(i): Promise<StageOutcome<PointsRun>> {
      const t = await callTask(deps.models, i.task, pointsData(i), '', PointsOutput as Contract<PointsOutput>);
      const p = t.primary;
      if (p === null) return skipOutcome('points:no_route', t.runs);
      const n = i.segments.length;
      const main = pointsVersion(p, n, t.runs.findIndex((r) => r.lane === p.route.lane && r.promptVersionId === p.route.promptVersionId));
      if (main === null) {
        return p.retryable
          ? { status: 'failed', output: null, note: `points:${p.failure}`, retryable: true, runs: t.runs }
          : { status: 'refused', output: null, note: `points:${p.failure}`, retryable: false, runs: t.runs };
      }
      const shadows = t.shadows.flatMap((s) => {
        const v = pointsVersion(s, n, t.runs.findIndex((r) => r.lane === s.route.lane && r.promptVersionId === s.route.promptVersionId));
        return v ? [v] : [];
      });
      return okOutcome({ ...main, lane, shadows }, t.runs);
    },
    persist: (tx, i, out, meta) => persistPoints(tx, i, out, meta),
    load: (tx, ref) => loadPoints(tx, ref),
  };
}

export async function persistPoints(tx: Tx, i: PointsInput, out: PointsRun, meta: { callId: string; stageRunId: string; runIds: readonly string[] }): Promise<string> {
  await tx.query(`update ai.next_point set is_current = false where lead_id = $1 and for_round = $2 and is_current and mode = 'active'`, [
    i.call.leadId,
    i.plan.forRound,
  ]);
  const insert = async (v: Version, mode: 'active' | 'shadow') => {
    const r = await tx.query<{ id: string }>(
      `insert into ai.next_point (tenant_id, lead_id, call_id, transcript_id, for_round, mode, lane, stage_run_id, prompt_version_id,
                                  model_version, points, is_current)
       values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $5 = 'active') returning id`,
      [i.call.leadId, meta.callId, i.transcriptId, i.plan.forRound, mode, out.lane, meta.stageRunId, v.promptVersionId, v.model, JSON.stringify(v.points)],
    );
    return r.rows[0]!.id;
  };
  const id = await insert(out, 'active');
  for (const s of out.shadows) await insert(s, 'shadow');
  return id;
}

export async function loadPoints(tx: Tx, id: string | null): Promise<StoredPoints> {
  const r = await tx.query<{ for_round: number; points: PointItem[] }>('select for_round, points from ai.next_point where id = $1', [id]);
  const x = r.rows[0];
  if (!x || id === null) throw new Error('짚을 포인트가 없음');
  return { id, forRound: x.for_round, points: x.points };
}
