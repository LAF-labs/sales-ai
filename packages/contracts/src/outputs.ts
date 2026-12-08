// 모델 출력의 계약. 모델에게는 api-schema.ts가 이 스키마에서 최소·최대 제약을 뺀 JSON 스키마를 보내고,
// 받은 뒤에는 여기 스키마(제약 포함)로 다시 검사한다. 근거는 발화 번호(ev)로만 받는다.
import { z } from 'zod';
import { Slot } from './slot.ts';

export const Ev = z.array(z.int().min(0)).min(1).max(12);

const Line = z.object({ text: z.string().min(1).max(120), ev: Ev });

// 통화 이해(Haiku 1회). 요약, 상황, 사실, 약속, 재통화 희망, 개념 후보, 잘한 것.
// 사실의 값: 숫자 항목은 말한 수 그대로의 온전한 수, 날짜 항목은 고객이 말한 월·일("MM-DD")이다.
// 날짜의 연도는 코드가 통화 날짜로 정한다(domain.resolveFactDate). 모델은 날짜를 계산하지 않는다.
export const ComprehendOutput = z.object({
  summary: z.string().min(1).max(600),
  situation: Line.nullable(),
  facts: z
    .array(
      z.object({
        key: z.string(),
        value: z.union([z.string(), z.number(), z.boolean(), z.array(z.string())]),
        ev: Ev,
      }),
    )
    .max(30),
  commitments: z
    .array(z.object({ by: z.enum(['rep', 'customer']), what: z.string().min(1).max(200), slot: Slot.nullable(), ev: Ev }))
    .max(5),
  callback: z.object({ slot: Slot, ev: Ev }).nullable(),
  concepts: z.array(z.object({ key: z.string(), ev: Ev })).max(20),
  strength: Line.nullable(),
});
export type ComprehendOutput = z.infer<typeof ComprehendOutput>;

// 판단 질문의 키. 결정 항목 다섯 개는 대조 단계가 따로 본다(확인 카드).
export const DECISION_KEYS = ['callback_requested', 'dnc_requested', 'purchase_intent', 'declined', 'other_person'] as const;
export type DecisionKey = (typeof DECISION_KEYS)[number];

// 전체 훑기(Jev 1회, 대체: Haiku). 고정 질문과 고객사 개념마다의 확률.
export const ScanOutput = z.object({
  questions: z.array(z.object({ key: z.string(), p: z.number().min(0).max(1) })),
  concepts: z.array(z.object({ key: z.string(), p: z.number().min(0).max(1) })),
});
export type ScanOutput = z.infer<typeof ScanOutput>;

// 관문 B(짧은 통화): 질문 4개.
export const GATE_B_KEYS = ['conversation', 'callback_requested', 'dnc_requested', 'other_person'] as const;
export const GateBOutput = z.object({
  questions: z.array(z.object({ key: z.enum(GATE_B_KEYS), p: z.number().min(0).max(1) })),
});
export type GateBOutput = z.infer<typeof GateBOutput>;

// 판단의 대체(생성형 모델). 판단 모델(Jev)과 같은 질문을 <questions>의 번호로 받고, 번호마다 '예'일 확률을 낸다.
// 빠진 번호는 답하지 않은 것으로 둔다(대조 단계가 없는 답처럼 다룬다). 없는 번호, 겹친 번호는 코드가 버린다.
export const JudgeFallbackOutput = z.object({
  answers: z.array(z.object({ q: z.int().min(1), p: z.number().min(0).max(1) })),
});
export type JudgeFallbackOutput = z.infer<typeof JudgeFallbackOutput>;

// 짚을 포인트(points 등급). 핵심 걸림돌 한 줄, 포인트 0~3개, 피할 것 한 줄. 근거가 부족하면 포인트 없이(빈 목록) 낸다.
// 길이와 개수는 여기서 거부하지 않는다: 비싼 호출을 글자 수 때문에 버리지 않고, 저장할 때 DB 트리거가
// 포인트 3개, 제목 40자, 이유 120자, 첫마디 80자, 걸림돌·피할 것 80자로 자르고 버린 수를 센다(150_brief_points.sql).
// 근거 없는 줄은 트리거가 버린다. track은 <tracks>의 줄 번호(1부터)이고 코드가 플레이북 항목으로 바꾼다.
const PointNote = z.object({ text: z.string().min(1), ev: z.array(z.int().min(0)) });
export const PointsOutput = z.object({
  obstacle: PointNote.nullable(),
  points: z.array(
    z.object({
      title: z.string().min(1),
      why: z.string(),
      opener: z.string().min(1),
      track: z.int().min(1).nullable(),
      ev: z.array(z.int().min(0)),
    }),
  ),
  avoid: PointNote.nullable(),
});
export type PointsOutput = z.infer<typeof PointsOutput>;
