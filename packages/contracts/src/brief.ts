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

export const BriefPoint = z.object({
  title: z.string(),
  why: z.string(),
  opener: z.string(),
  concept_key: z.string().nullable(),
  evidence: z.array(EvidenceRange).min(1),
});

export const BriefContent = z.object({
  cells: z.array(BriefCell),
  points: z.array(BriefPoint),
  coaching: z.object({
    missed: z.object({ text: z.string(), src: z.array(SourceRef).min(1) }).nullable(),
    strength: z.object({ text: z.string(), src: z.array(SourceRef).min(1) }).nullable(),
  }),
});
export type BriefContent = z.infer<typeof BriefContent>;
