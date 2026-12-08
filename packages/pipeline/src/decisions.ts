// 코드가 내린 결정의 기록(ai.decision). 입력은 식별자와 해시만, 출력은 결정 그 자체. 같은 입력이면 한 줄이다.
// 재현 시험: 저장된 입력으로 결정 함수를 다시 돌려 출력이 같은지 본다(docs/design/08 1.3).
import type { Tx } from '@sales-ai/db';
import { inputHash } from './hash.ts';

export interface DecisionRecord {
  readonly kind: string; // reconcile.cards, follow_up.timing, points.plan 등
  readonly leadId: string;
  readonly callId: string | null;
  readonly policy: string; // 결정 함수@버전
  readonly snapshotAsOf: string | null;
  readonly draw: number | null;
  readonly inputs: Record<string, unknown>;
  readonly output: unknown;
  readonly chosenProbability: number | null;
}

export async function recordDecision(tx: Tx, d: DecisionRecord): Promise<string> {
  const hash = inputHash({ policy: d.policy, inputs: d.inputs, draw: d.draw, asOf: d.snapshotAsOf });
  const ins = await tx.query<{ id: string }>(
    `insert into ai.decision (tenant_id, kind, lead_id, call_id, policy, snapshot_as_of, draw, inputs, output, chosen_probability, input_hash)
     values (app.tenant_id(), $1, $2, $3, $4, $5::date, $6, $7, $8, $9, $10)
     on conflict (tenant_id, kind, lead_id, input_hash) do nothing
     returning id`,
    [d.kind, d.leadId, d.callId, d.policy, d.snapshotAsOf, d.draw, JSON.stringify(d.inputs), JSON.stringify(d.output), d.chosenProbability, hash],
  );
  if (ins.rows[0]) return ins.rows[0].id;
  const found = await tx.query<{ id: string }>('select id from ai.decision where kind = $1 and lead_id = $2 and input_hash = $3', [
    d.kind,
    d.leadId,
    hash,
  ]);
  return found.rows[0]!.id;
}
