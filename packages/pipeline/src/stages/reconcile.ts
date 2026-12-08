// 대조(코드): 저장한 통화 분석과 훑기(또는 관문 B)를 합쳐 관찰, 확인 카드(최대 2장), 통화 라벨과 차수를 만든다.
// 모델을 부르지 않는다. 규칙은 domain.reconcile, domain.labelCall에 있다.
import type { Segment } from '@sales-ai/contracts';
import { labelCall, reconcile, RECONCILE_VERSION, type CallLabel, type ObservationOut } from '@sales-ai/domain';
import type { Tx } from '@sales-ai/db';
import { recordDecision } from '../decisions.ts';
import type { CallInfo, ConceptInfo, QuestionSetInfo } from '../read.ts';
import { okOutcome, type Stage } from '../stage.ts';
import { toGateBOutput, toScanOutput, type StoredJudge } from './judge.ts';
import type { StoredAnalysis } from './comprehend.ts';

export interface ReconcileStageInput {
  readonly call: CallInfo;
  readonly transcriptId: string;
  readonly segments: readonly Segment[];
  readonly short: boolean; // 관문 B 경로(발화 6개 미만)
  readonly analysis: StoredAnalysis | null;
  readonly scan: StoredJudge | null;
  readonly scanSet: QuestionSetInfo | null; // 개념 틀 질문을 가려내는 데 쓴다
  readonly gateB: StoredJudge | null;
  readonly concepts: readonly ConceptInfo[];
  readonly haikuPrecision: Readonly<Record<string, number>>;
}

export interface ReconcileStageOut {
  readonly decisionId: string;
  readonly label: CallLabel;
  readonly roundNo: number | null; // 대화면 이 통화의 차수
  readonly observations: number;
  readonly cards: number;
}

export interface Computed {
  readonly observations: ObservationOut[];
  readonly decisions: Record<string, number>;
  readonly cards: ReturnType<typeof reconcile>['cards'];
  readonly label: CallLabel;
  readonly dropped: Record<string, number>;
}

export const RECONCILE_POLICY = `reconcile@${RECONCILE_VERSION}`;

// 연결 통화 하나의 대조를 계산한다(순수). 단계의 run과 재현 시험이 같은 함수를 쓴다.
export function computeReconcile(i: ReconcileStageInput): Computed {
  const conceptKeys = new Set(i.concepts.map((c) => c.key));
  const r = reconcile({
    segments: i.segments,
    analysis: i.analysis?.analysis ?? null,
    scan: i.scan ? toScanOutput(i.scan.value.answers, i.scanSet) : null,
    scanSource: i.scan?.value.source ?? 'jev',
    gateB: i.gateB ? toGateBOutput(i.gateB.value.answers) : null,
    conceptKeys,
    haikuPrecision: i.haikuPrecision,
  });
  const label = labelCall({ short: i.short, gateB: i.gateB ? toGateBOutput(i.gateB.value.answers) : null, decisions: r.decisions });
  return { observations: r.observations, decisions: r.decisions, cards: r.cards, label, dropped: r.dropped };
}

export const reconcileStage: Stage<ReconcileStageInput, Computed, ReconcileStageOut> = {
  name: 'reconcile',
  version: 1,
  hashInput: (i) => ({
    v: RECONCILE_VERSION,
    transcript: i.transcriptId,
    analysis: i.analysis?.id ?? null,
    scan: i.scan?.id ?? null,
    gateB: i.gateB?.id ?? null,
    concepts: i.concepts.map((c) => c.key).sort(),
    precision: i.haikuPrecision,
  }),
  run: async (i) => okOutcome(computeReconcile(i)),
  async persist(tx, i, out, meta) {
    const c = out;
    const decisionId = await recordDecision(tx, {
      kind: 'reconcile.cards',
      leadId: i.call.leadId,
      callId: meta.callId,
      policy: RECONCILE_POLICY,
      snapshotAsOf: null,
      draw: null,
      inputs: { transcript: i.transcriptId, analysis: i.analysis?.id ?? null, scan: i.scan?.id ?? null, gate_b: i.gateB?.id ?? null },
      output: { decisions: c.decisions, cards: c.cards.map((x) => `${x.kind}:${x.itemKey}`), label: c.label, dropped: c.dropped },
      chosenProbability: null,
    });

    // 관찰: 이 통화의 AI 관찰을 새로 쓴다(사람의 관찰은 그대로 둔다).
    const conceptId = new Map(i.concepts.map((x) => [x.key, x.id]));
    await tx.query(`update ai.observation set is_current = false where call_id = $1 and is_current and source <> 'human'`, [meta.callId]);
    for (const o of c.observations) {
      const id = conceptId.get(o.conceptKey);
      if (!id) continue;
      await tx.query(
        `insert into ai.observation (tenant_id, call_id, lead_id, concept_id, transcript_id, evidence, confidence, source, judge_pass_id)
         values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8)
         on conflict (tenant_id, call_id, concept_id) where is_current do nothing`,
        [meta.callId, i.call.leadId, id, i.transcriptId, JSON.stringify(o.evidence), o.confidence, o.source, o.basis === 'scan' ? (i.scan?.id ?? null) : null],
      );
    }

    // 확인 카드: 통화당 한 번 만든다. 이미 있으면(다시 처리) 그대로 둔다(답한 카드를 지우지 않는다).
    for (const k of c.cards) {
      await tx.query(
        `insert into ai.confirmation_card (tenant_id, call_id, lead_id, rank, kind, item_key, probability, proposed, evidence, decision_id)
         values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, $9)
         on conflict do nothing`,
        [meta.callId, i.call.leadId, k.rank, k.kind, k.itemKey, k.probability, k.proposed === null ? null : JSON.stringify(k.proposed), JSON.stringify(k.evidence), decisionId],
      );
    }

    const source = i.scan?.value.source ?? i.gateB?.value.source ?? 'rule';
    await tx.query('select core.label_call($1, $2, $3, $4)', [meta.callId, c.label.conversationClass, c.label.outcome, c.label.outcome ? source : null]);
    return decisionId;
  },
  async load(tx: Tx, ref) {
    const r = await tx.query<{ output: { label: CallLabel }; call_id: string; round_no: number | null; obs: number; cards: number }>(
      `select d.output, d.call_id, k.round_no,
              (select count(*)::int from ai.observation o where o.call_id = d.call_id and o.is_current and o.source <> 'human') as obs,
              (select count(*)::int from ai.confirmation_card c where c.call_id = d.call_id) as cards
       from ai.decision d join core.call k on k.id = d.call_id where d.id = $1`,
      [ref],
    );
    const x = r.rows[0];
    if (!x) throw new Error('대조 결정이 없음');
    return { decisionId: ref!, label: x.output.label, roundNo: x.round_no, observations: x.obs, cards: x.cards };
  },
};
