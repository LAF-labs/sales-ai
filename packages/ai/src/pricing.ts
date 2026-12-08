// 원가 계산(순수). 단가는 platform.model_price의 그날 행이다. 코드에 단가를 두지 않는다.
import type { Usage } from './types.ts';

export interface ModelPrice {
  readonly inputPerMtok: number;
  readonly outputPerMtok: number;
  readonly cacheReadPerMtok: number;
  readonly cacheWrite5mPerMtok: number;
  readonly cacheWrite1hPerMtok: number;
  readonly batchDiscount: number; // 0.5면 반값
  readonly longInputThreshold: number | null; // 이 토큰 수를 넘는 요청은 긴 입력 단가
  readonly longInputPerMtok: number | null;
  readonly longOutputPerMtok: number | null;
}

export function costUsd(u: Usage, price: ModelPrice, opts: { readonly batch: boolean }): number {
  const promptTokens = u.input + u.cacheRead + u.cacheWrite5m + u.cacheWrite1h;
  const long = price.longInputThreshold !== null && promptTokens > price.longInputThreshold;
  const inRate = long && price.longInputPerMtok !== null ? price.longInputPerMtok : price.inputPerMtok;
  const outRate = long && price.longOutputPerMtok !== null ? price.longOutputPerMtok : price.outputPerMtok;
  const scale = long && price.longInputPerMtok !== null ? price.longInputPerMtok / price.inputPerMtok : 1;
  const raw =
    u.input * inRate +
    u.output * outRate +
    u.cacheRead * price.cacheReadPerMtok * scale +
    u.cacheWrite5m * price.cacheWrite5mPerMtok * scale +
    u.cacheWrite1h * price.cacheWrite1hPerMtok * scale;
  return (raw / 1e6) * (opts.batch ? 1 - price.batchDiscount : 1);
}
