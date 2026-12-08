// 한 줄 전사 형식: "12|C|네 그럼 목요일 오후에 다시 주세요"(번호|화자|내용).
// JSON 키와 시각을 빼서 입력 토큰을 줄인다. 근거는 번호로만 받는다(docs/design/08 3장).
import type { EvidenceRange, Segment } from '@sales-ai/contracts';

export function toLines(segments: readonly Segment[]): string {
  return segments.map((s) => `${s.seq}|${s.speaker}|${s.text.replace(/[\r\n]+/g, ' ').trim()}`).join('\n');
}

// 모델이 낸 발화 번호 목록을 DB의 구간 형식으로 바꾼다. 없는 번호는 버리고, 이어진 번호는 한 구간으로 합친다.
// 남는 것이 없으면 null(근거 없음 → 그 항목은 저장하지 않는다).
export function evToRanges(ev: readonly number[], segmentCount: number): EvidenceRange[] | null {
  const seqs = [...new Set(ev.filter((n) => Number.isInteger(n) && n >= 0 && n < segmentCount))].sort((a, b) => a - b);
  if (seqs.length === 0) return null;
  const out: EvidenceRange[] = [];
  for (const n of seqs) {
    const last = out[out.length - 1];
    if (last && last.to_seq + 1 === n) last.to_seq = n;
    else out.push({ from_seq: n, to_seq: n });
  }
  return out;
}

export function segmentsIn(segments: readonly Segment[], ranges: readonly EvidenceRange[]): Segment[] {
  return segments.filter((s) => ranges.some((r) => s.seq >= r.from_seq && s.seq <= r.to_seq));
}

// 본문 없이 쓸 수 있는 수치(core.transcript.metrics). 화면의 대화 비율, 코칭의 독백 길이에 쓴다.
export interface TranscriptMetrics {
  readonly segments: number;
  readonly rep_segments: number;
  readonly customer_segments: number;
  readonly rep_char_share: number; // 영업사원 글자 수 / 전체(0~1, 소수 둘째 자리)
  readonly longest_rep_run: number; // 영업사원이 끊기지 않고 이어 말한 발화 수의 최댓값
}

export function transcriptMetrics(segments: readonly Segment[]): TranscriptMetrics {
  let rep = 0;
  let cust = 0;
  let repChars = 0;
  let allChars = 0;
  let run = 0;
  let longest = 0;
  for (const s of segments) {
    const n = [...s.text].length;
    allChars += n;
    if (s.speaker === 'R') {
      rep++;
      repChars += n;
      run++;
      longest = Math.max(longest, run);
    } else {
      cust++;
      run = 0;
    }
  }
  return {
    segments: segments.length,
    rep_segments: rep,
    customer_segments: cust,
    rep_char_share: allChars === 0 ? 0 : Math.round((repChars / allChars) * 100) / 100,
    longest_rep_run: longest,
  };
}
