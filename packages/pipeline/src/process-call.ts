// 통화 한 건의 파이프라인(docs/design/08 3장). 단계는 러너가 돌리고, 여기는 순서와 갈래만 정한다.
//   관문 A → 전사·가림 → (짧으면) 관문 B / (아니면) 이해 ∥ 훑기 → 대조 → 카드 → 계획 → 짚을 포인트 → 브리프
// 단계마다 정본이 남으므로 중간에 실패해 작업을 다시 해도 끝난 단계(모델 호출)는 다시 부르지 않는다.
import { localDate } from '@sales-ai/domain';
import type { TenantContext, Tx } from '@sales-ai/db';
import { buildBrief } from './brief.ts';
import { systemContext } from './context.ts';
import type { PipelineDeps } from './ports.ts';
import { generatePoints } from './points.ts';
import {
  loadCall,
  loadCardBefore,
  loadConcepts,
  loadFactDefs,
  loadHaikuPrecision,
  loadKnownPii,
  loadPlaybook,
  loadQuestionSets,
  loadUpload,
  type UploadInfo,
} from './read.ts';
import { StageRunner, type StageResult } from './stage.ts';
import { comprehendStage, COMPREHEND_SCHEMA, COMPREHEND_TASK } from './stages/comprehend.ts';
import { gateA } from './stages/gate-a.ts';
import { judgeFallbackSchema, judgeFallbackTask, judgeSetKey, judgeStage } from './stages/judge.ts';
import { loadCandidates, planStage } from './stages/plan.ts';
import { reconcileStage } from './stages/reconcile.ts';
import { transcribeStage } from './stages/transcribe.ts';
import { resolveTask } from './tasks.ts';

// 발화가 이보다 적으면 짧은 통화(관문 B의 질문 4개만)
export const SHORT_CALL_SEGMENTS = 6;
export const DEFAULT_CONTROL_SHARE = 0.3;

export type ProcessStatus = 'done' | 'skipped' | 'retry';

export interface ProcessResult {
  readonly status: ProcessStatus;
  readonly note: string | null; // 짧은 코드
  readonly costUsd: number;
  readonly briefId: string | null;
}

export async function processCall(deps: PipelineDeps, tenantId: string, callId: string): Promise<ProcessResult> {
  const ctx = systemContext(tenantId);
  const tx = <T>(fn: (t: Tx) => Promise<T>) => deps.db.withTenant(ctx, fn);
  const runner = new StageRunner(deps.db, ctx);
  const now = deps.clock();
  let cost = 0;
  const add = <O>(r: StageResult<O>) => {
    if (!r.cached) cost += r.costUsd;
    return r;
  };
  const end = (status: ProcessStatus, note: string | null, briefId: string | null = null): ProcessResult => ({ status, note, costUsd: cost, briefId });

  const call = await tx((t) => loadCall(t, callId));
  if (!call) return end('skipped', 'call_not_found');
  const today = localDate(now.toISOString(), call.timeZone);

  // 1. 관문 A: 미연결, 짧은 통화는 시도로만 남는다.
  const a = add(await runner.run(callId, gateA, { call }));
  const upload = await tx((t) => loadUpload(t, callId));
  if (a.status !== 'ok') {
    await tx((t) => t.query('select core.label_call($1, $2, null, null)', [callId, call.connected === true ? 'brief' : 'no_answer']));
    if (upload) await deleteAudio(deps, ctx, upload);
    return end('skipped', a.note);
  }
  if (!upload) {
    await tx((t) => t.query(`update core.call set capture_status = 'no_recording' where id = $1 and capture_status in ('none', 'pending_upload')`, [callId]));
    return end('skipped', 'no_recording');
  }

  // 2. 전사 + 가림. 저장이 끝난 뒤 음성을 지운다.
  const known = await tx((t) => loadKnownPii(t, deps.cipher, call.tenantId, call.contactId));
  const tr = add(await runner.run(callId, transcribeStage(deps), { call, upload, known }));
  if (tr.status !== 'ok' || !tr.output) return end(tr.retryable ? 'retry' : 'skipped', tr.note);
  await deleteAudio(deps, ctx, upload);
  const transcript = tr.output;
  const short = transcript.segments.length < SHORT_CALL_SEGMENTS;

  // 3. 읽기 재료(한 거래): 개념, 사실 목록, 카드, 플레이북, 판단 묶음, 경로.
  const kind = short ? 'gate_b' : 'scan';
  const ref = await tx(async (t) => ({
    concepts: await loadConcepts(t),
    facts: await loadFactDefs(t),
    card: await loadCardBefore(t, call.contactId, call.startedAt),
    playbook: await loadPlaybook(t, call.leadId),
    sets: await loadQuestionSets(t, judgeSetKey(kind)),
    fallback: await resolveTask(t, judgeFallbackTask(kind), callId, today, judgeFallbackSchema(kind)),
    comprehend: short ? null : await resolveTask(t, COMPREHEND_TASK, callId, today, COMPREHEND_SCHEMA),
    precision: await loadHaikuPrecision(t),
  }));
  const judgeIn = { call, transcriptId: transcript.id, segments: transcript.segments, sets: ref.sets, concepts: ref.concepts, playbook: ref.playbook, fallback: ref.fallback };

  // 4. 짧은 통화는 관문 B, 아니면 이해와 훑기를 함께.
  const [cm, jd] = await Promise.all([
    ref.comprehend
      ? runner.run(callId, comprehendStage(deps), {
          call,
          transcriptId: transcript.id,
          segments: transcript.segments,
          card: ref.card,
          task: ref.comprehend,
          conceptKeys: new Set(ref.concepts.map((c) => c.key)),
          facts: ref.facts,
        })
      : Promise.resolve(null),
    runner.run(callId, judgeStage(kind, deps), judgeIn),
  ]);
  if (cm) add(cm);
  add(jd);
  const retry = [cm, jd].find((r) => r?.status === 'failed' && r.retryable);
  if (retry) return end('retry', retry.note);

  // 5. 대조: 관찰, 확인 카드, 통화 라벨과 차수.
  const rc = add(
    await runner.run(callId, reconcileStage, {
      call,
      transcriptId: transcript.id,
      segments: transcript.segments,
      short,
      analysis: cm?.status === 'ok' ? cm.output : null,
      scan: !short && jd.status === 'ok' ? jd.output : null,
      scanSet: short ? null : ref.sets.active,
      gateB: short && jd.status === 'ok' ? jd.output : null,
      concepts: ref.concepts,
      haikuPrecision: ref.precision,
    }),
  );
  if (rc.status !== 'ok' || !rc.output) return end('retry', rc.note);
  const label = rc.output.label;

  // 6. 카드(SQL 재계산)와 계획 재료.
  const planIn = await tx(async (t) => {
    await t.query('select ai.rebuild_customer_card($1)', [call.contactId]);
    const lead = (await t.query<{ status: string; round_count: number }>('select status, round_count from core.lead where id = $1', [call.leadId])).rows[0]!;
    const forRound = (rc.output!.roundNo ?? lead.round_count) + 1;
    const scheduled = await t.query<{ at: Date }>(
      `select scheduled_at as at from core.follow_up where lead_id = $1 and status = 'scheduled' and scheduled_at >= $2 order by scheduled_at limit 1`,
      [call.leadId, now],
    );
    const draw = await t.query<{ d: number }>(`select app.decision_draw('points_control', $1, $2) as d`, [call.leadId, forRound]);
    const share = await t.query<{ s: number | null }>(
      `select (settings #>> '{points,control_share}')::double precision as s from platform.tenant where id = app.tenant_id()`,
    );
    return {
      call,
      reconcileId: rc.output!.decisionId,
      label,
      leadStatus: lead.status,
      forRound,
      candidates: label.conversationClass === 'conversation' ? await loadCandidates(t, callId) : [],
      scheduledAt: scheduled.rows[0]?.at.toISOString() ?? null,
      today,
      now: now.toISOString(),
      controlDraw: draw.rows[0]!.d,
      controlShare: share.rows[0]?.s ?? DEFAULT_CONTROL_SHARE,
    };
  });

  // 7. 계획: 재통화 권장과 포인트 계획.
  const pl = add(await runner.run(callId, planStage, planIn));
  if (pl.status !== 'ok' || !pl.output) return end('retry', pl.note);
  const plan = pl.output;

  // 8. 짚을 포인트: 오늘이면 지금, 내일 이후면 배치(30분마다 모아 제출), 대조군이면 만들지 않는다.
  if (plan.plan.run && !plan.plan.control) {
    if (plan.plan.lane === 'realtime') {
      const pt = await generatePoints(deps, tenantId, callId, { runner, plan, transcript, today });
      if (!('cached' in pt && pt.cached)) cost += pt.costUsd; // 정본을 다시 읽은 것이면 이번 원가는 0
      if (pt.status === 'failed' && pt.retryable) {
        // 포인트가 늦어도 브리프는 템플릿 칸으로 먼저 나간다. 포인트는 따로 다시 한다.
        await tx((t) => t.query(`select app.enqueue_job('points.generate', 'call', $1, now() + interval '1 minute')`, [callId]));
      }
    } else {
      await tx((t) => t.query(`select app.enqueue_job('points.batch_submit', 'tenant', $1, date_bin('30 minutes', now(), '2000-01-01') + interval '30 minutes')`, [tenantId]));
    }
  }

  // 9. 브리프(다음 차수). 대화가 아니면 만들지 않는다.
  if (label.conversationClass !== 'conversation') return end('done', `class:${label.conversationClass}`);
  const brief = await tx((t) => buildBrief(t, call.leadId, plan.forRound, now));
  return end('done', null, brief?.id ?? null);
}

// 음성 삭제와 삭제 기록. 저장소가 지운 것을 확인한 뒤 기록한다. 실패하면 delete_after가 지난 뒤 청소 작업이 지운다.
export async function deleteAudio(deps: PipelineDeps, ctx: TenantContext, upload: UploadInfo): Promise<void> {
  if (upload.deleted) return;
  await deps.audio.delete(upload.objectKey);
  await deps.db.withTenant(ctx, (t) =>
    t.query(`update core.recording_upload set status = 'deleted', deleted_at = now(), delete_verified_at = now() where id = $1 and deleted_at is null`, [
      upload.id,
    ]),
  );
}
