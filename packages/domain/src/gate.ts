// 변경 관문의 판정(docs/design/05-evaluation.md 6장, 08 6장). 숫자는 모두 코드가 비교한다.
//   정확도  재현율, 정밀도 모두 활성 대비 -2%p 이내(비열등)
//   원가    통화당 원가가 활성의 110% 이하
//   지연    p95가 단계 예산 이하
//   표본    단계별 최소 표본(정답 세트 50, 그림자 300, 일부 적용 300)
export interface GateMetrics {
  readonly n: number;
  readonly recall: number;
  readonly precision: number;
  readonly costPerCallUsd: number;
  readonly p95LatencyMs: number;
}
export type GateStage = 'gold' | 'shadow' | 'canary';
export const MIN_N: Readonly<Record<GateStage, number>> = { gold: 50, shadow: 300, canary: 300 };
export const NON_INFERIORITY = 0.02;
export const COST_RATIO = 1.1;

export function evaluateGate(
  stage: GateStage,
  candidate: GateMetrics,
  baseline: GateMetrics | null,
  latencyBudgetMs: number,
): { passed: boolean; reasons: string[] } {
  const reasons: string[] = [];
  if (candidate.n < MIN_N[stage]) reasons.push(`sample_below_min:${candidate.n}<${MIN_N[stage]}`);
  if (baseline) {
    if (candidate.recall < baseline.recall - NON_INFERIORITY) reasons.push('recall_inferior');
    if (candidate.precision < baseline.precision - NON_INFERIORITY) reasons.push('precision_inferior');
    if (candidate.costPerCallUsd > baseline.costPerCallUsd * COST_RATIO) reasons.push('cost_over_110pct');
  }
  if (candidate.p95LatencyMs > latencyBudgetMs) reasons.push('p95_over_budget');
  return { passed: reasons.length === 0, reasons };
}
