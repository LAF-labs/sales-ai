// 시점 슬롯: 모델은 고객이 말한 때를 이 형태로만 낸다. 날짜 계산은 DB의 core.resolve_slot이 한다.
// core.slot_is_valid(050_core_sales.sql)와 같은 규칙이다. 바꾸면 둘을 함께 바꾼다.
import { z } from 'zod';

const Weekday = z.object({
  kind: z.literal('weekday'),
  weekday: z.int().min(1).max(7),
  week: z.enum(['this', 'next', 'unspecified']),
});
const Relative = z.object({
  kind: z.literal('relative'),
  amount: z.int().min(0).max(365),
  unit: z.enum(['minute', 'hour', 'day', 'week', 'month']),
});
const DateDay = z.object({
  kind: z.literal('date'),
  day: z.int().min(1).max(31),
  month: z.int().min(1).max(12).nullable(),
});
const Period = z.object({
  kind: z.literal('period'),
  period: z.enum(['weekend', 'this_week', 'next_week', 'month_start', 'month_mid', 'month_end', 'next_month']),
});
const NoDay = z.object({ kind: z.literal('none') });

export const Slot = z.object({
  day: z.discriminatedUnion('kind', [Weekday, Relative, DateDay, Period, NoDay]),
  part: z.enum(['morning', 'lunch', 'afternoon', 'evening', 'night', 'any']),
  time: z.object({ hour: z.int().min(0).max(23), minute: z.int().min(0).max(59) }).nullable(),
  approx: z.boolean(),
});
export type Slot = z.infer<typeof Slot>;
