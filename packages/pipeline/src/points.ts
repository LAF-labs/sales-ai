// 짚을 포인트를 지금 만든다(다음 통화가 오늘). processCall과 points.generate 작업(실패한 포인트 다시 하기)이 쓴다.
import { localDate } from '@sales-ai/domain';
import type { Tx } from '@sales-ai/db';
import { buildBrief } from './brief.ts';
import type { PipelineDeps } from './ports.ts';
import { loadCall, loadCard, type CallInfo } from './read.ts';
import { StageRunner, type StageResult } from './stage.ts';
import { loadPlan, type StoredPlan } from './stages/plan.ts';
import { loadPreviousPoints, pointsStage, POINTS_SCHEMA, POINTS_TASK, type PointsInput, type StoredPoints } from './stages/points.ts';
import { loadTranscript, type StoredTranscript } from './stages/transcribe.ts';
import { resolveTask } from './tasks.ts';
import { loadTracks } from './tracks.ts';
import { systemContext } from './context.ts';

// 카드의 반론 중 앞의 둘(최근 순)에 맞는 화법을 붙인다. 실시간과 배치가 같은 입력을 만든다.
export async function pointsInput(
  tx: Tx,
  deps: Pick<PipelineDeps, 'cipher'>,
  call: CallInfo,
  plan: StoredPlan,
  transcript: StoredTranscript,
  today: string,
): Promise<PointsInput> {
  const card = await loadCard(tx, call.contactId);
  const objections = (Array.isArray(card?.card['objections']) ? (card!.card['objections'] as Array<{ key?: unknown }>) : [])
    .map((o) => String(o.key))
    .slice(0, 2);
  const { tracks } = await loadTracks(tx, call.leadId, objections);
  const previous = await loadPreviousPoints(tx, call);
  const task = await resolveTask(tx, POINTS_TASK, call.id, today, POINTS_SCHEMA);
  return { call, transcriptId: transcript.id, segments: transcript.segments, card, plan, tracks, previous, task };
}

// 통화의 마지막 포인트 계획과 현재 전사본.
export async function loadPointsContext(
  tx: Tx,
  deps: Pick<PipelineDeps, 'cipher'>,
  callId: string,
): Promise<{ call: CallInfo; plan: StoredPlan; transcript: StoredTranscript } | null> {
  const call = await loadCall(tx, callId);
  if (!call) return null;
  const d = await tx.query<{ id: string }>(`select id from ai.decision where kind = 'points.plan' and call_id = $1 order by created_at desc limit 1`, [callId]);
  const t = await tx.query<{ id: string }>('select id from core.transcript where call_id = $1 and is_current', [callId]);
  if (!d.rows[0] || !t.rows[0]) return null;
  return { call, plan: await loadPlan(tx, d.rows[0].id), transcript: await loadTranscript(tx, deps.cipher, t.rows[0].id) };
}

export async function generatePoints(
  deps: PipelineDeps,
  tenantId: string,
  callId: string,
  pre?: { runner: StageRunner; plan: StoredPlan; transcript: StoredTranscript; today: string },
): Promise<StageResult<StoredPoints> | { status: 'skipped'; note: string; costUsd: 0; retryable: false }> {
  const ctx = systemContext(tenantId);
  const runner = pre?.runner ?? new StageRunner(deps.db, ctx);
  const got = await deps.db.withTenant(ctx, async (tx) => {
    const base = pre ? { call: (await loadCall(tx, callId))!, plan: pre.plan, transcript: pre.transcript } : await loadPointsContext(tx, deps, callId);
    if (!base) return null;
    const today = pre?.today ?? localDate(deps.clock().toISOString(), base.call.timeZone);
    return pointsInput(tx, deps, base.call, base.plan, base.transcript, today);
  });
  if (!got) return { status: 'skipped', note: 'points:no_plan', costUsd: 0, retryable: false };
  const p = got.plan.plan;
  if (!p.run || p.control) return { status: 'skipped', note: 'points:not_planned', costUsd: 0, retryable: false };
  return runner.run(callId, pointsStage(deps), got);
}

// points.generate 작업: 포인트를 만들고 그 차수의 브리프를 다시 만든다.
export async function pointsJob(deps: PipelineDeps, tenantId: string, callId: string): Promise<{ status: 'done' | 'retry' | 'skipped'; note: string | null }> {
  const r = await generatePoints(deps, tenantId, callId);
  if (r.status === 'failed') return { status: r.retryable ? 'retry' : 'skipped', note: r.note };
  if (r.status !== 'ok' || !('output' in r) || !r.output) return { status: 'skipped', note: r.note };
  const out = r.output;
  await deps.db.withTenant(systemContext(tenantId), async (tx) => {
    const lead = await tx.query<{ lead_id: string }>('select lead_id from core.call where id = $1', [callId]);
    if (lead.rows[0]) await buildBrief(tx, lead.rows[0].lead_id, out.forRound, deps.clock());
  });
  return { status: 'done', note: null };
}
