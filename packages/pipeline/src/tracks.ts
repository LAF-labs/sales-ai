// 걸림돌(반론)에 맞는 승인 화법과 그 통계. 짚을 포인트의 입력과 브리프의 걸림돌·권장 화법 칸이 같은 것을 읽는다.
//   화법   문의 플레이북의 active 버전 항목 중 그 반론 개념을 가리키는 것(sections[].concept_ids)
//   통계   kb.relation_stat의 최근 스냅숏: 반론 맥락의 성사율(won), 반론 + 화법의 다음 대화 진행률(advanced)
import type { Tx } from '@sales-ai/db';

export interface TrackInfo {
  readonly playbookVersionId: string;
  readonly itemKey: string; // 플레이북 항목 키(sections[].key)
  readonly obstacleKey: string;
  readonly label: string; // 항목 제목
  readonly body: string; // 항목 본문(300자까지)
  readonly statId: string | null;
  readonly rate: number | null;
  readonly n: number | null;
}

export interface ObstacleStat {
  readonly statId: string;
  readonly conceptKey: string;
  readonly nLeads: number;
  readonly rate: number;
}

export async function loadTracks(tx: Tx, leadId: string, objectionKeys: readonly string[]): Promise<{ tracks: TrackInfo[]; obstacleStats: ObstacleStat[] }> {
  if (objectionKeys.length === 0) return { tracks: [], obstacleStats: [] };
  const t = await tx.query<{ pv_id: string; item_key: string; obstacle_key: string; title: string; body: string; stat_id: string | null; rate: number | null; n: number | null }>(
    `with obj as (
       select c.id, c.key, u.ord from unnest($2::text[]) with ordinality u(key, ord)
       join kb.concept c on c.key = u.key and c.ctype = 'objection' and c.status = 'active'
     ),
     pv as (
       select v.id, v.sections
       from core.lead l
       join kb.playbook p on p.tenant_id = l.tenant_id and (p.product_id = l.product_id or p.product_id is null)
       join kb.playbook_version v on v.tenant_id = p.tenant_id and v.playbook_id = p.id and v.status = 'active'
       where l.id = $1
       order by (p.product_id is null), p.id limit 1
     ),
     sec as (
       select pv.id as pv_id, s ->> 'key' as item_key, s ->> 'title' as title, coalesce(s ->> 'body', '') as body,
              s -> 'concept_ids' as cids, t.ord
       from pv cross join lateral jsonb_array_elements(pv.sections) with ordinality t(s, ord)
       where jsonb_typeof(s -> 'concept_ids') = 'array' and s ? 'title' and s ? 'key'
     )
     select sec.pv_id, sec.item_key, obj.key as obstacle_key, sec.title, left(sec.body, 300) as body,
            st.id as stat_id, st.rate_shrunk as rate, st.n_leads as n
     from obj
     join sec on sec.cids ? obj.id::text
     left join lateral (
       select c.id from kb.concept c where c.ctype = 'talk_track' and sec.cids ? c.id::text order by c.id limit 1
     ) tt on true
     left join lateral (
       select r.id, r.rate_shrunk, r.n_leads from kb.relation_stat r
       where r.metric = 'advanced' and r.context_concept_id = obj.id and r.subject_concept_id = tt.id
       order by r.as_of desc limit 1
     ) st on true
     order by obj.ord, sec.ord`,
    [leadId, [...objectionKeys]],
  );
  const s = await tx.query<{ id: string; key: string; n_leads: number; rate_shrunk: number }>(
    `select distinct on (c.key) r.id, c.key, r.n_leads, r.rate_shrunk
     from kb.relation_stat r join kb.concept c on c.id = r.context_concept_id
     where r.metric = 'won' and r.subject_concept_id is null and c.key = any ($1::text[])
     order by c.key, r.as_of desc`,
    [[...objectionKeys]],
  );
  return {
    tracks: t.rows.map((x) => ({ playbookVersionId: x.pv_id, itemKey: x.item_key, obstacleKey: x.obstacle_key, label: x.title, body: x.body, statId: x.stat_id, rate: x.rate, n: x.n })),
    obstacleStats: s.rows.map((x) => ({ statId: x.id, conceptKey: x.key, nLeads: x.n_leads, rate: x.rate_shrunk })),
  };
}

// 짚을 포인트에 넣는 화법은 앞의 넷까지. 모델은 줄 번호(1부터)로 화법을 가리킨다.
export const POINT_TRACKS = 4;

// 짚을 포인트에 넣는 화법 자료: 한 줄에 하나(번호|반론|화법|다음 대화 진행률|문의 수|본문).
export function tracksDigest(tracks: readonly TrackInfo[]): string {
  if (tracks.length === 0) return 'none';
  const pct = (x: number | null) => (x === null ? '-' : `${Math.round(x * 100)}%`);
  return tracks
    .slice(0, POINT_TRACKS)
    .map((t, n) => [n + 1, t.obstacleKey, t.label, pct(t.rate), t.n ?? '-', t.body.replace(/[\r\n|]+/g, ' ')].join('|'))
    .join('\n');
}
