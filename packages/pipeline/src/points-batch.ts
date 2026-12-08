// 짚을 포인트 배치(다음 통화가 내일 이후). 30분마다 모아 제출하고(points.batch_submit), 끝난 배치를 받는다(points.batch_collect).
// 제출할 때 단계 기록을 실행 중(running)으로 열고, 받을 때 그 기록을 닫는다. 입력 해시는 제출 때 것이 정본의 열쇠다.
// 요청 본문은 저장하지 않는다(배치 기록에는 id만). 배치에는 그림자를 넣지 않는다.
import { PointsOutput } from '@sales-ai/contracts';
import { localDate } from '@sales-ai/domain';
import type { ModelRequest } from '@sales-ai/ai';
import type { Tx } from '@sales-ai/db';
import { buildBrief } from './brief.ts';
import { systemContext } from './context.ts';
import { loadPointsContext, pointsInput } from './points.ts';
import type { PipelineDeps } from './ports.ts';
import { okOutcome, StageRunner, type StageOutcome } from './stage.ts';
import { pointsData, pointsStage, pointsVersion, POINTS_SCHEMA, POINTS_TASK, type PointsRun } from './stages/points.ts';
import { judgeAttempt, requestFor, routeById, runRecord, type Contract } from './tasks.ts';

export const BATCH_MAX_ITEMS = 500;
const PENDING_DAYS = 3; // 이보다 오래된 계획은 다음 통화가 지났을 것이므로 보내지 않는다
const RUNNING_HOURS = 26; // 배치는 24시간 안에 끝난다. 그보다 오래 열린 기록은 버려진 것으로 본다

interface BatchItem {
  custom_id: string; // 단계 기록 id(사업자 custom_id 형식에 맞는다)
  call_id: string;
  stage_run_id: string;
  prompt_version_id: string;
  lane: 'active' | 'canary';
}

// 보낼 것: 배치 차선이고 대조군이 아닌 최근 계획 중, 그 차수의 포인트가 아직 없고 열린 기록도 없는 것.
async function pendingCalls(tx: Tx): Promise<string[]> {
  const r = await tx.query<{ call_id: string }>(
    `select distinct on (d.lead_id, (d.output ->> 'for_round')) d.call_id
     from ai.decision d
     join core.lead l on l.id = d.lead_id and l.status not in ('won', 'lost', 'invalid', 'do_not_contact')
     where d.kind = 'points.plan' and d.created_at > now() - make_interval(days => $1)
       and (d.output ->> 'run')::boolean and d.output ->> 'lane' = 'batch' and not (d.output ->> 'control')::boolean
       and not exists (select 1 from ai.next_point p
                       where p.lead_id = d.lead_id and p.for_round = (d.output ->> 'for_round')::int and p.is_current and p.mode = 'active')
       and not exists (select 1 from ai.stage_run s
                       where s.call_id = d.call_id and s.stage = 'points' and s.status = 'running'
                         and s.started_at > now() - make_interval(hours => $2))
     order by d.lead_id, (d.output ->> 'for_round'), d.created_at desc
     limit $3`,
    [PENDING_DAYS, RUNNING_HOURS, BATCH_MAX_ITEMS],
  );
  return r.rows.map((x) => x.call_id);
}

export async function submitPointsBatch(deps: PipelineDeps, tenantId: string): Promise<{ submitted: number; realtime: number }> {
  const ctx = systemContext(tenantId);
  const runner = new StageRunner(deps.db, ctx);
  const stage = pointsStage(deps, 'batch');
  const calls = await deps.db.withTenant(ctx, pendingCalls);
  const byProvider = new Map<string, Array<{ item: BatchItem; req: ModelRequest }>>();
  let realtime = 0;
  for (const callId of calls) {
    const input = await deps.db.withTenant(ctx, async (tx) => {
      const base = await loadPointsContext(tx, deps, callId);
      if (!base) return null;
      return pointsInput(tx, deps, base.call, base.plan, base.transcript, localDate(deps.clock().toISOString(), base.call.timeZone));
    });
    const primary = input?.task.routes.find((r) => r.route.isPrimary);
    if (!input || !primary) continue;
    if (!deps.batches[primary.route.provider]) {
      // 배치가 없는 공급자는 실시간으로 한다.
      await runner.run(callId, pointsStage(deps), input);
      realtime++;
      continue;
    }
    const opened = await runner.begin(callId, stage, input);
    if ('done' in opened) continue;
    const item: BatchItem = {
      custom_id: opened.stageRunId,
      call_id: callId,
      stage_run_id: opened.stageRunId,
      prompt_version_id: primary.route.promptVersionId,
      lane: primary.route.lane === 'canary' ? 'canary' : 'active',
    };
    const list = byProvider.get(primary.route.provider) ?? [];
    list.push({ item, req: requestFor(input.task, primary, pointsData(input), '') });
    byProvider.set(primary.route.provider, list);
  }

  let submitted = 0;
  for (const [provider, list] of byProvider) {
    let externalId: string;
    try {
      externalId = await deps.batches[provider]!.submit(list.map((x) => ({ customId: x.item.custom_id, req: x.req })));
    } catch (err) {
      for (const x of list) await runner.abandon(x.item.stage_run_id, 'batch_submit_failed');
      throw err;
    }
    await deps.db.withTenant(ctx, (tx) =>
      tx.query(`insert into ai.model_batch (tenant_id, task_key, provider, external_id, items) values (app.tenant_id(), $1, $2, $3, $4)`, [
        POINTS_TASK,
        provider,
        externalId,
        JSON.stringify(list.map((x) => x.item)),
      ]),
    );
    submitted += list.length;
  }
  if (submitted > 0) {
    await deps.db.withTenant(ctx, (tx) => tx.query(`select app.enqueue_job('points.batch_collect', 'tenant', $1, now() + interval '10 minutes')`, [tenantId]));
  }
  return { submitted, realtime };
}

// 끝난 배치를 받아 포인트를 저장하고 그 차수의 브리프를 다시 만든다. 아직 안 끝난 배치가 있으면 pending: true.
export async function collectPointsBatches(deps: PipelineDeps, tenantId: string): Promise<{ collected: number; pending: boolean }> {
  const ctx = systemContext(tenantId);
  const runner = new StageRunner(deps.db, ctx);
  const stage = pointsStage(deps, 'batch');
  const open = await deps.db.withTenant(ctx, (tx) =>
    tx.query<{ id: string; provider: string; external_id: string; items: BatchItem[] }>(
      `select id, provider, external_id, items from ai.model_batch where status = 'submitted' order by submitted_at`,
    ),
  );
  let collected = 0;
  let pending = false;
  for (const b of open.rows) {
    const client = deps.batches[b.provider];
    if (!client) continue;
    const got = await client.collect(b.external_id);
    if (!got.done) {
      pending = true;
      continue;
    }
    for (const item of b.items) {
      const result = got.results.get(item.custom_id);
      const ready = await deps.db.withTenant(ctx, async (tx) => {
        const base = await loadPointsContext(tx, deps, item.call_id);
        if (!base) return null;
        const today = localDate(deps.clock().toISOString(), base.call.timeZone);
        const input = await pointsInput(tx, deps, base.call, base.plan, base.transcript, today);
        const rr = await routeById(tx, item.prompt_version_id, item.lane, today, POINTS_SCHEMA);
        return rr ? { input, rr } : null;
      });
      if (!ready) {
        await runner.abandon(item.stage_run_id, 'batch_context_missing');
        continue;
      }
      let outcome: StageOutcome<PointsRun>;
      if (!result) {
        outcome = { status: 'failed', output: null, note: 'batch_missing_result', retryable: true, runs: [] };
      } else {
        const attempt = judgeAttempt(ready.rr, result, PointsOutput as Contract<PointsOutput>);
        const run = runRecord(POINTS_TASK, ready.rr, null, result, true, result.ok && attempt.value === null);
        const v = pointsVersion(attempt, ready.input.segments.length, 0);
        outcome = v
          ? okOutcome({ ...v, lane: 'batch', shadows: [] }, [run])
          : { status: attempt.retryable ? 'failed' : 'refused', output: null, note: `points:${attempt.failure}`, retryable: attempt.retryable, runs: [run] };
      }
      const done = await runner.finish(item.stage_run_id, item.call_id, stage, ready.input, outcome);
      if (done.status === 'ok' && done.output) {
        const forRound = done.output.forRound;
        await deps.db.withTenant(ctx, (tx) => buildBrief(tx, ready.input.call.leadId, forRound, deps.clock()));
      }
      collected++;
    }
    await deps.db.withTenant(ctx, (tx) => tx.query(`update ai.model_batch set status = 'collected', collected_at = now() where id = $1`, [b.id]));
  }
  return { collected, pending };
}
