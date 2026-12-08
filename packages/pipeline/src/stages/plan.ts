// 계획(코드): 재통화 권장(SQL core.follow_up_candidates의 첫 후보)과 짚을 포인트 계획(domain.planPoints).
// 시각과 난수는 인자로 받는다. 결정은 ai.decision에 입력(id와 날짜), 출력, 난수와 함께 남긴다.
import { planPoints, POINTS_POLICY, type CallLabel, type PointsPlan } from '@sales-ai/domain';
import type { Tx } from '@sales-ai/db';
import { recordDecision } from '../decisions.ts';
import type { CallInfo } from '../read.ts';
import { okOutcome, type Stage } from '../stage.ts';

export interface FollowUpCandidate {
  readonly rank: number;
  readonly basis: string;
  readonly action: 'call' | 'close' | 'stop_contact';
  readonly from: string | null; // ISO
  readonly to: string | null;
  readonly flags: readonly string[];
}

export interface PlanInput {
  readonly call: CallInfo;
  readonly reconcileId: string; // 대조 결정(라벨과 차수의 출처)
  readonly label: CallLabel;
  readonly leadStatus: string; // 라벨을 붙인 뒤의 문의 상태
  readonly forRound: number; // 다음 통화의 차수
  readonly candidates: readonly FollowUpCandidate[];
  readonly scheduledAt: string | null; // 영업사원이 확정한 다음 통화(있으면 그것이 우선)
  readonly today: string; // 고객사 시간대의 오늘
  readonly now: string; // ISO
  readonly controlDraw: number; // app.decision_draw('points_control', 문의, 차수)
  readonly controlShare: number;
}

export interface PlanRun {
  readonly recommendation: FollowUpCandidate | null;
  readonly nextCallAt: string | null;
  readonly plan: PointsPlan;
}

export interface StoredPlan extends PlanRun {
  readonly planDecisionId: string;
  readonly forRound: number;
}

export const FOLLOW_UP_POLICY = 'follow_up_candidates@1';

export function computePlan(i: PlanInput): PlanRun {
  const recommendation = i.candidates[0] ?? null;
  const recommendedAt = recommendation?.action === 'call' ? recommendation.from : null;
  const nextCallAt = i.scheduledAt ?? recommendedAt;
  const plan = planPoints({
    connected: i.call.connected === true,
    conversationClass: i.label.conversationClass,
    leadStatus: i.leadStatus,
    nextCallAt,
    now: i.now,
    timeZone: i.call.timeZone,
    controlDraw: i.controlDraw,
    controlShare: i.controlShare,
  });
  return { recommendation, nextCallAt, plan };
}

export const planStage: Stage<PlanInput, PlanRun, StoredPlan> = {
  name: 'plan',
  version: 1,
  hashInput: (i) => ({
    reconcile: i.reconcileId,
    status: i.leadStatus,
    round: i.forRound,
    candidates: i.candidates,
    scheduled: i.scheduledAt,
    today: i.today,
    share: i.controlShare,
  }),
  run: async (i) => okOutcome(computePlan(i)),
  async persist(tx, i, out, meta) {
    const rec = out.recommendation;
    if (rec) {
      // 새 권장이 앞선 권장을 대신한다. 영업사원이 확정한 일정(scheduled)은 건드리지 않는다.
      await tx.query(`update core.follow_up set status = 'expired' where lead_id = $1 and status = 'recommended'`, [i.call.leadId]);
      await tx.query(
        `insert into core.follow_up (tenant_id, lead_id, after_call_id, round_no, policy_id, recommended_from, recommended_to,
                                     recommendation, recommended_action)
         values (app.tenant_id(), $1, $2, $3, (core.policy_for_lead($1)).id, $4, $5, $6, $7)`,
        [
          i.call.leadId,
          meta.callId,
          i.forRound,
          rec.from,
          rec.to,
          JSON.stringify({ basis: rec.basis, flags: rec.flags, alternatives: i.candidates.slice(1) }),
          rec.action,
        ],
      );
    }
    await recordDecision(tx, {
      kind: 'follow_up.timing',
      leadId: i.call.leadId,
      callId: meta.callId,
      policy: FOLLOW_UP_POLICY,
      snapshotAsOf: i.today,
      draw: null,
      inputs: { call: meta.callId, reconcile: i.reconcileId },
      output: { candidates: i.candidates, chosen: rec?.rank ?? null },
      chosenProbability: null,
    });
    return recordDecision(tx, {
      kind: 'points.plan',
      leadId: i.call.leadId,
      callId: meta.callId,
      policy: POINTS_POLICY,
      snapshotAsOf: i.today,
      draw: i.controlDraw,
      inputs: { call: meta.callId, reconcile: i.reconcileId, for_round: i.forRound, next_call_at: out.nextCallAt, share: i.controlShare },
      output: { ...out.plan, for_round: i.forRound, next_call_at: out.nextCallAt, recommendation: rec },
      chosenProbability: out.plan.run ? (out.plan.control ? i.controlShare : 1 - i.controlShare) : null,
    });
  },
  load: (tx, ref) => loadPlan(tx, ref),
};

export async function loadPlan(tx: Tx, decisionId: string | null): Promise<StoredPlan> {
  const r = await tx.query<{ output: PointsPlan & { for_round: number; next_call_at: string | null; recommendation: FollowUpCandidate | null } }>(
    'select output from ai.decision where id = $1',
    [decisionId],
  );
  const o = r.rows[0]?.output;
  if (!o || decisionId === null) throw new Error('계획 결정이 없음');
  const plan: PointsPlan = o.run ? { run: true, lane: o.lane, control: o.control } : { run: false, reason: o.reason };
  return { planDecisionId: decisionId, forRound: o.for_round, nextCallAt: o.next_call_at, recommendation: o.recommendation, plan };
}

// SQL 후보를 읽는다(core.follow_up_candidates). 순서와 시각은 SQL이 정한다.
export async function loadCandidates(tx: Tx, callId: string): Promise<FollowUpCandidate[]> {
  const r = await tx.query<{ rank: number; basis: string; recommended_action: FollowUpCandidate['action']; window_from: Date | null; window_to: Date | null; flags: string[] }>(
    'select rank, basis, recommended_action, window_from, window_to, flags from core.follow_up_candidates($1) order by rank',
    [callId],
  );
  return r.rows.map((x) => ({
    rank: x.rank,
    basis: x.basis,
    action: x.recommended_action,
    from: x.window_from?.toISOString() ?? null,
    to: x.window_to?.toISOString() ?? null,
    flags: x.flags,
  }));
}
