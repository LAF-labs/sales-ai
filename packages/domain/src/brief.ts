// 브리프: 계획(코드) + 템플릿 칸 + 짚을 포인트. 모델이 글을 쓰지 않는다. 칸은 출처 id를 받아야만 문장을 만든다.
// 템플릿 문구는 화면 문구라 코드에 둔다(모델 프롬프트가 아니다). 바꾸면 TEMPLATE_VERSION을 올린다.
import type { BriefCell, BriefContent, BriefNote, BriefPoint, EvidenceRange, SourceRef } from '@sales-ai/contracts';

export const TEMPLATE_VERSION = 1;
const CELL_MAX = 80;

export interface CardFact {
  readonly key: string;
  readonly label: string;
  readonly value: string;
  readonly stale: boolean;
  readonly conflict: boolean;
}
export interface BriefInput {
  readonly kind: 'first' | 'followup';
  readonly lead: { readonly id: string; readonly formAnswers: ReadonlyArray<{ label: string; value: string }> };
  readonly campaign: { readonly id: string; readonly name: string; readonly creative: string | null } | null;
  readonly analysis: { readonly id: string; readonly situation: string | null; readonly strength: string | null } | null;
  readonly card: {
    readonly id: string;
    readonly facts: readonly CardFact[]; // 카드 순서(중요도 순)
    readonly objections: ReadonlyArray<{ key: string; label: string }>;
    readonly commitments: ReadonlyArray<{ by: 'rep' | 'customer'; what: string }>;
    readonly toAsk: ReadonlyArray<{ key: string; label: string }>;
  } | null;
  // 걸림돌(반론) 맥락의 통계: 관계 통계의 맥락 행
  readonly obstacleStats: ReadonlyArray<{ readonly statId: string; readonly conceptKey: string; readonly nLeads: number; readonly rate: number }>;
  // 걸림돌에 맞는 승인 화법(플레이북)과 그 통계
  readonly tracks: ReadonlyArray<{
    readonly playbookVersionId: string;
    readonly obstacleKey: string;
    readonly label: string;
    readonly statId: string | null;
    readonly rate: number | null;
    readonly n: number | null;
  }>;
  readonly missed: { readonly judgePassId: string; readonly label: string } | null;
  // 짚을 포인트 한 판(ai.next_point). 걸림돌·포인트·피할 것이 모두 비었으면 AI 판단 묶음을 보이지 않는다.
  readonly points: {
    readonly id: string;
    readonly obstacle: BriefNote | null;
    readonly items: readonly BriefPoint[];
    readonly avoid: BriefNote | null;
  } | null;
  readonly controlArm: boolean;
}

function clip(s: string): string {
  const t = s.replace(/\s+/g, ' ').trim();
  return [...t].length <= CELL_MAX ? t : [...t].slice(0, CELL_MAX - 1).join('') + '…';
}
const pct = (x: number) => `${Math.round(x * 100)}%`;

function cell(slot: BriefCell['slot'], text: string, src: SourceRef[]): BriefCell | null {
  if (text.trim() === '' || src.length === 0) return null;
  return { slot, text: clip(text), src };
}

export function renderBrief(input: BriefInput): BriefContent {
  const cells: Array<BriefCell | null> = [];
  const card = input.card;
  const cardSrc: SourceRef[] = card ? [{ type: 'customer_card', id: card.id }] : [];

  if (input.kind === 'first') {
    const form = input.lead.formAnswers.filter((a) => a.value.trim() !== '').slice(0, 4);
    cells.push(cell('form', form.map((a) => `${a.label}: ${a.value}`).join(' · '), [{ type: 'lead', id: input.lead.id }]));
    if (input.campaign) {
      cells.push(
        cell('ad', [input.campaign.name, input.campaign.creative].filter(Boolean).join(' — '), [
          { type: 'campaign', id: input.campaign.id },
        ]),
      );
    }
  } else if (input.analysis?.situation) {
    cells.push(cell('situation', input.analysis.situation, [{ type: 'call_analysis', id: input.analysis.id }]));
  }

  if (card) {
    const facts = card.facts.slice(0, 4).map((f) => `${f.label}: ${f.value}${f.conflict ? '(엇갈림)' : f.stale ? '(오래됨)' : ''}`);
    cells.push(cell('facts', facts.join(' · '), cardSrc));

    const obstacles = card.objections.slice(0, 2);
    const statSrc: SourceRef[] = [];
    const obsText = obstacles.map((o) => {
      const st = input.obstacleStats.find((s) => s.conceptKey === o.key);
      if (!st) return o.label;
      statSrc.push({ type: 'relation_stat', id: st.statId });
      return `${o.label}(같은 반론 문의 ${st.nLeads}건, 성사 ${pct(st.rate)})`;
    });
    cells.push(cell('obstacles', obsText.join(' · '), [...cardSrc, ...statSrc]));

    const ours = card.commitments.filter((m) => m.by === 'rep').map((m) => m.what);
    const theirs = card.commitments.filter((m) => m.by === 'customer').map((m) => m.what);
    cells.push(
      cell('commitments', [ours.length ? `우리: ${ours.join(', ')}` : '', theirs.length ? `고객: ${theirs.join(', ')}` : '']
        .filter(Boolean)
        .join(' / '), cardSrc),
    );
    cells.push(cell('ask_first', card.toAsk.map((a) => a.label).join(', '), cardSrc));

    const top = obstacles[0];
    const track = top ? input.tracks.find((t) => t.obstacleKey === top.key) : input.tracks[0];
    if (track) {
      const stat = track.rate !== null && track.n !== null ? ` (이 화법 뒤 다음 대화 ${pct(track.rate)}, ${track.n}건)` : '';
      const src: SourceRef[] = [{ type: 'playbook_version', id: track.playbookVersionId }];
      if (track.statId) src.push({ type: 'relation_stat', id: track.statId });
      cells.push(cell('talk_track', `${track.label}${stat}`, src));
    }
  }

  const p = input.kind === 'followup' && !input.controlArm ? input.points : null;
  const focus =
    p && (p.obstacle || p.items.length > 0 || p.avoid)
      ? { next_point_id: p.id, obstacle: p.obstacle, points: [...p.items], avoid: p.avoid }
      : null;
  return {
    cells: cells.filter((x): x is BriefCell => x !== null),
    focus,
    coaching: {
      missed: input.missed ? { text: clip(`놓친 것: ${input.missed.label}`), src: [{ type: 'judge_pass', id: input.missed.judgePassId }] } : null,
      strength:
        input.analysis?.strength
          ? { text: clip(`잘한 것: ${input.analysis.strength}`), src: [{ type: 'call_analysis', id: input.analysis.id }] }
          : null,
    },
  };
}

export type { EvidenceRange };
