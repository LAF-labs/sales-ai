// 짚을 포인트(points 등급): 핵심 걸림돌 한 줄, 다음 통화에서 짚을 것 0~3개(근거 발화, 연결할 승인 화법), 피할 것 한 줄.
// 포인트는 시점, 순위, 배정을 바꾸지 못한다. 근거가 부족하면 모델이 포인트 없이 낸다.
// 다음 통화가 오늘이면 실시간(이 단계), 내일 이후면 배치(points-batch.ts)가 같은 요청을 만든다.
// 근거가 실재하지 않는 줄, 넘치는 포인트, 없는 화법은 저장할 때 DB 트리거가 버린다(150_brief_points.sql).
import { PointsOutput, toApiSchema, type BriefNote, type BriefPoint, type Segment } from '@sales-ai/contracts';
import { evToRanges, toLines } from '@sales-ai/domain';
import type { DataSection, ModelClient } from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import { cardDigest } from '../digest.ts';
import type { CallInfo, CardInfo } from '../read.ts';
import { okOutcome, skipOutcome, type Stage, type StageOutcome } from '../stage.ts';
import { callTask, routeGap, type Attempt, type Contract, type ResolvedTask } from '../tasks.ts';
import { POINT_TRACKS, tracksDigest, type TrackInfo } from '../tracks.ts';
import type { StoredPlan } from './plan.ts';

export const POINTS_TASK = 'call.points';
export const POINTS_SCHEMA = toApiSchema(PointsOutput);

// 이 통화 전에 영업사원이 받은 포인트(이 차수의 브리프에 보인 것). 모델은 이번 전사본에서 그 결과를 읽는다.
export interface PreviousPoints {
  readonly id: string;
  readonly obstacle: string | null;
  readonly points: ReadonlyArray<{ readonly title: string; readonly opener: string }>;
}

export interface PointsInput {
  readonly call: CallInfo;
  readonly transcriptId: string;
  readonly segments: readonly Segment[];
  readonly card: CardInfo | null;
  readonly plan: StoredPlan;
  readonly tracks: readonly TrackInfo[];
  readonly previous: PreviousPoints | null;
  readonly task: ResolvedTask;
}

// 저장할 포인트 한 줄: 화법은 플레이북 항목 키로 넘기고, 트리거가 그 버전의 항목인지 확인해 제목을 붙인다.
export interface PointDraft {
  readonly title: string;
  readonly why: string;
  readonly opener: string;
  readonly track_key: string | null;
  readonly evidence: Array<{ from_seq: number; to_seq: number }>;
}

export interface NoteDraft {
  readonly text: string;
  readonly evidence: Array<{ from_seq: number; to_seq: number }>;
}

interface Version {
  readonly obstacle: NoteDraft | null;
  readonly points: PointDraft[];
  readonly avoid: NoteDraft | null;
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
  readonly obstacle: BriefNote | null;
  readonly points: BriefPoint[];
  readonly avoid: BriefNote | null;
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

const oneLine = (s: string) => s.replace(/[\r\n]+/g, ' ').trim();

export function previousDigest(p: PreviousPoints | null): string {
  if (p === null || (p.obstacle === null && p.points.length === 0)) return 'none';
  const lines = p.obstacle ? [`obstacle: ${oneLine(p.obstacle)}`] : [];
  p.points.forEach((x, n) => lines.push(`${n + 1}. ${oneLine(x.title)} | ${oneLine(x.opener)}`));
  return lines.join('\n');
}

// 실시간과 배치가 같은 요청을 만든다(같은 입력이면 같은 바이트). 긴 전사본이 앞, 짧은 자료가 뒤.
export function pointsData(i: PointsInput): DataSection[] {
  return [
    { tag: 'transcript', body: toLines(i.segments) },
    { tag: 'card', body: cardDigest(i.card?.card ?? null) },
    { tag: 'previous_points', body: previousDigest(i.previous) },
    { tag: 'tracks', body: tracksDigest(i.tracks) },
    { tag: 'plan', body: planDigest(i.plan, i.call.timeZone) },
  ];
}

// 입력에 넣은 화법의 플레이북 버전(트리거가 화법 키를 이 버전의 항목과 맞춰 본다).
export const pointsPlaybookVersion = (i: PointsInput): string | null => i.tracks[0]?.playbookVersionId ?? null;

function note(n: PointsOutput['obstacle'], segmentCount: number): NoteDraft | null {
  if (n === null) return null;
  return { text: n.text, evidence: evToRanges(n.ev, segmentCount) ?? [] };
}

export function toDrafts(out: PointsOutput, tracks: readonly TrackInfo[], segmentCount: number): Pick<Version, 'obstacle' | 'points' | 'avoid'> {
  const shown = tracks.slice(0, POINT_TRACKS);
  return {
    obstacle: note(out.obstacle, segmentCount),
    points: out.points.map((p) => ({
      title: p.title,
      why: p.why,
      opener: p.opener,
      track_key: p.track === null ? null : (shown[p.track - 1]?.itemKey ?? `#${p.track}`), // 없는 번호는 트리거가 버린다
      evidence: evToRanges(p.ev, segmentCount) ?? [],
    })),
    avoid: note(out.avoid, segmentCount),
  };
}

export function pointsVersion(a: Attempt<PointsOutput>, i: Pick<PointsInput, 'tracks' | 'segments'>, runIndex: number): Version | null {
  if (a.value === null) return null;
  return { ...toDrafts(a.value, i.tracks, i.segments.length), promptVersionId: a.route.promptVersionId, model: a.result.model ?? a.route.model, runIndex };
}

export function pointsStage(deps: { models: ModelClient }, lane: 'realtime' | 'batch' = 'realtime'): Stage<PointsInput, PointsRun, StoredPoints> {
  return {
    name: 'points',
    version: 1,
    hashInput: (i) => ({
      transcript: i.transcriptId,
      card: i.card?.hash ?? null,
      plan: i.plan.planDecisionId,
      tracks: i.tracks.slice(0, POINT_TRACKS).map((t) => [t.playbookVersionId, t.itemKey, t.obstacleKey, t.statId]),
      previous: i.previous?.id ?? null,
      task: i.task.fingerprint,
    }),
    async run(i): Promise<StageOutcome<PointsRun>> {
      const t = await callTask(deps.models, i.task, pointsData(i), '', PointsOutput as Contract<PointsOutput>);
      const p = t.primary;
      if (p === null) return skipOutcome(`points:${routeGap(i.task)}`, t.runs);
      const main = pointsVersion(p, i, t.runs.findIndex((r) => r.lane === p.route.lane && r.promptVersionId === p.route.promptVersionId));
      if (main === null) {
        return p.retryable
          ? { status: 'failed', output: null, note: `points:${p.failure}`, retryable: true, runs: t.runs }
          : { status: 'refused', output: null, note: `points:${p.failure}`, retryable: false, runs: t.runs };
      }
      const shadows = t.shadows.flatMap((s) => {
        const v = pointsVersion(s, i, t.runs.findIndex((r) => r.lane === s.route.lane && r.promptVersionId === s.route.promptVersionId));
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
  const json = (x: unknown) => (x === null ? null : JSON.stringify(x));
  const insert = async (v: Version, mode: 'active' | 'shadow') => {
    const r = await tx.query<{ id: string }>(
      `insert into ai.next_point (tenant_id, lead_id, call_id, transcript_id, for_round, mode, lane, stage_run_id, prompt_version_id,
                                  model_version, playbook_version_id, obstacle, points, avoid, is_current)
       values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $5 = 'active') returning id`,
      [
        i.call.leadId,
        meta.callId,
        i.transcriptId,
        i.plan.forRound,
        mode,
        out.lane,
        meta.stageRunId,
        v.promptVersionId,
        v.model,
        pointsPlaybookVersion(i),
        json(v.obstacle),
        JSON.stringify(v.points),
        json(v.avoid),
      ],
    );
    return r.rows[0]!.id;
  };
  const id = await insert(out, 'active');
  for (const s of out.shadows) await insert(s, 'shadow');
  return id;
}

export async function loadPoints(tx: Tx, id: string | null): Promise<StoredPoints> {
  const r = await tx.query<{ for_round: number; obstacle: BriefNote | null; points: BriefPoint[]; avoid: BriefNote | null }>(
    'select for_round, obstacle, points, avoid from ai.next_point where id = $1',
    [id],
  );
  const x = r.rows[0];
  if (!x || id === null) throw new Error('짚을 포인트가 없음');
  return { id, forRound: x.for_round, obstacle: x.obstacle, points: x.points, avoid: x.avoid };
}

// 이 통화 전에 보인 포인트: 이 차수의 브리프 가운데 통화 시작 전에 만든 마지막 판의 포인트.
export async function loadPreviousPoints(tx: Tx, call: CallInfo): Promise<PreviousPoints | null> {
  if (call.roundNo === null || call.roundNo < 2) return null;
  const r = await tx.query<{ id: string; obstacle: BriefNote | null; points: BriefPoint[] }>(
    `select np.id, np.obstacle, np.points
     from ai.brief b join ai.next_point np on np.tenant_id = b.tenant_id and np.id = b.points_id
     where b.lead_id = $1 and b.round_no = $2 and b.created_at < $3
     order by b.created_at desc limit 1`,
    [call.leadId, call.roundNo, call.startedAt],
  );
  const x = r.rows[0];
  if (!x) return null;
  return { id: x.id, obstacle: x.obstacle?.text ?? null, points: x.points.map((p) => ({ title: p.title, opener: p.opener })) };
}
