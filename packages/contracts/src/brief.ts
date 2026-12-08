// 브리프의 저장 형태(ai.brief.content). 칸마다 출처가 하나 이상 있어야 한다(DB 검사와 같다).
import { z } from 'zod';
import { EvidenceRange } from './transcript.ts';

export const BRIEF_SLOTS = ['situation', 'facts', 'obstacles', 'commitments', 'ask_first', 'talk_track', 'form', 'ad'] as const;
export type BriefSlot = (typeof BRIEF_SLOTS)[number];

export const SourceRef = z.object({
  type: z.enum(['call_analysis', 'customer_card', 'relation_stat', 'playbook_version', 'custom_field_def', 'lead', 'campaign', 'judge_pass']),
  id: z.string().min(1),
});
export type SourceRef = z.infer<typeof SourceRef>;

export const BriefCell = z.object({
  slot: z.enum(BRIEF_SLOTS),
  text: z.string().min(1),
  src: z.array(SourceRef).min(1),
});
export type BriefCell = z.infer<typeof BriefCell>;

// 짚을 포인트(ai.next_point에서 그대로 옮긴다). track은 연결한 승인 화법(플레이북 항목)이다.
export const BriefPoint = z.object({
  title: z.string(),
  why: z.string(),
  opener: z.string(),
  track: z.object({ key: z.string(), title: z.string() }).nullable(),
  evidence: z.array(EvidenceRange).min(1),
});
export type BriefPoint = z.infer<typeof BriefPoint>;

export const BriefNote = z.object({ text: z.string(), evidence: z.array(EvidenceRange).min(1) });
export type BriefNote = z.infer<typeof BriefNote>;

// AI 판단 묶음(화면에 AI 판단으로 표시한다). 대조군이거나 포인트를 만들지 않았으면 null.
export const BriefFocus = z.object({
  next_point_id: z.string(),
  obstacle: BriefNote.nullable(),
  points: z.array(BriefPoint),
  avoid: BriefNote.nullable(),
});
export type BriefFocus = z.infer<typeof BriefFocus>;

export const BriefContent = z.object({
  cells: z.array(BriefCell),
  focus: BriefFocus.nullable(),
  coaching: z.object({
    missed: z.object({ text: z.string(), src: z.array(SourceRef).min(1) }).nullable(),
    strength: z.object({ text: z.string(), src: z.array(SourceRef).min(1) }).nullable(),
  }),
});
export type BriefContent = z.infer<typeof BriefContent>;
