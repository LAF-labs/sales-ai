// 전사본의 발화. 가린 뒤의 것만 이 형태로 파이프라인을 돈다(가리기 전 발화는 전사 단계의 메모리 안에만 있다).
import { z } from 'zod';

export const Speaker = z.enum(['R', 'C']); // R: 영업사원, C: 고객
export type Speaker = z.infer<typeof Speaker>;

export const Segment = z.object({
  seq: z.int().min(0),
  speaker: Speaker,
  text: z.string(),
});
export type Segment = z.infer<typeof Segment>;

// DB의 근거 구간 형식(ai.normalize_evidence와 같다)
export const EvidenceRange = z.object({ from_seq: z.int().min(0), to_seq: z.int().min(0) });
export type EvidenceRange = z.infer<typeof EvidenceRange>;
