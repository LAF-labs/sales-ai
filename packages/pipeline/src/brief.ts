// 브리프 만들기(코드와 템플릿, 모델 호출 없음). 입력을 모아 domain.renderBrief로 칸을 만들고 ai.brief에 보여 줄 그대로 저장한다.
// 입력 해시가 같으면 같은 브리프다(다시 열어도 같다). 카드의 "오래됨"은 now로 판정하므로 날이 지나면 새 판이 된다.
// 통화 파이프라인 끝과 배치 포인트를 받은 뒤 시스템 컨텍스트에서 부른다(놓친 것 코칭은 판단 문서를 읽어야 한다).
import { renderBrief, TEMPLATE_VERSION, type BriefInput, type CardFact } from '@sales-ai/domain';
import type { BriefNote, BriefPoint } from '@sales-ai/contracts';
import type { Tx } from '@sales-ai/db';
import { inputHash } from './hash.ts';
import { loadTracks } from './tracks.ts';

type Obj = Record<string, unknown>;
const arr = (x: unknown): Obj[] => (Array.isArray(x) ? (x.filter((e) => typeof e === 'object' && e !== null) as Obj[]) : []);
const show = (v: unknown) => (Array.isArray(v) ? v.map(String).join(', ') : typeof v === 'boolean' ? (v ? '예' : '아니오') : String(v));

export interface BuiltBrief {
  readonly id: string;
  readonly created: boolean;
}

export async function collectBriefInput(tx: Tx, leadId: string, roundNo: number, now: Date): Promise<{ input: BriefInput; planDecisionId: string | null } | null> {
  const lead = (
    await tx.query<{ contact_id: string; campaign_id: string | null; form_answers: unknown }>(
      'select contact_id, campaign_id, form_answers from core.lead where id = $1',
      [leadId],
    )
  ).rows[0];
  if (!lead) return null;

  const formAnswers = Array.isArray(lead.form_answers)
    ? arr(lead.form_answers).map((a) => ({ label: String(a['question'] ?? a['label'] ?? ''), value: show(a['answer'] ?? a['value'] ?? '') }))
    : Object.entries((lead.form_answers ?? {}) as Obj).map(([k, v]) => ({ label: k, value: show(v) }));

  const campaign = lead.campaign_id
    ? (await tx.query<{ id: string; name: string | null; creative_summary: string | null }>('select id, name, creative_summary from core.campaign where id = $1', [lead.campaign_id])).rows[0]
    : undefined;

  const analysis = (
    await tx.query<{ id: string; situation: string | null; strength: string | null }>(
      `select a.id, a.situation ->> 'text' as situation, a.strength ->> 'text' as strength
       from ai.call_analysis a join core.call k on k.id = a.call_id
       where a.lead_id = $1 and a.is_current and a.mode = 'active'
       order by k.started_at desc limit 1`,
      [leadId],
    )
  ).rows[0];

  const cardRow = (await tx.query<{ id: string; card: Obj }>('select id, card from ai.customer_card where contact_id = $1', [lead.contact_id])).rows[0];
  const labels = new Map(
    (await tx.query<{ key: string; label: string }>(`select key, label from core.custom_field_def where status = 'active'`)).rows.map((x) => [x.key, x.label]),
  );
  const concepts = new Map(
    (await tx.query<{ key: string; label: string }>(`select key, label from kb.concept where status = 'active'`)).rows.map((x) => [x.key, x.label]),
  );

  let card: BriefInput['card'] = null;
  if (cardRow) {
    const c = cardRow.card;
    const facts: CardFact[] = arr(c['facts']).map((f) => ({
      key: String(f['key']),
      label: labels.get(String(f['key'])) ?? String(f['key']),
      value: show(f['value']),
      stale: typeof f['stale_at'] === 'string' && new Date(f['stale_at']) <= now,
      conflict: f['conflict'] !== undefined,
    }));
    // 쉬는(dormant) 개념은 브리프에서 무시한다(개념 이름표가 active인 것만 남긴다).
    const objections = arr(c['objections'])
      .map((o) => String(o['key']))
      .filter((k) => concepts.has(k))
      .map((k) => ({ key: k, label: concepts.get(k)! }));
    const commitments = arr(c['commitments']).map((m) => ({ by: m['by'] === 'customer' ? ('customer' as const) : ('rep' as const), what: String(m['what']) }));
    const toAsk = (Array.isArray(c['to_ask']) ? (c['to_ask'] as unknown[]) : []).map(String).map((k) => ({ key: k, label: labels.get(k) ?? k }));
    card = { id: cardRow.id, facts, objections, commitments, toAsk };
  }

  const { tracks, obstacleStats } = await loadTracks(tx, leadId, (card?.objections ?? []).slice(0, 2).map((o) => o.key));

  // 놓친 것: 마지막 훑기에서 플레이북 틀 질문의 답이 0.5 미만인 첫 항목(플레이북 순서).
  const missedRow = (
    await tx.query<{ id: string; title: string }>(
      `with jp as (
         select p.id, p.question_set_id, p.results from ai.judge_pass p join core.call k on k.id = p.call_id
         where p.lead_id = $1 and p.is_current and p.mode = 'active'
         order by k.started_at desc limit 1
       ),
       tkey as (
         select d.key from jp
         join platform.question_set_member m on m.set_id = jp.question_set_id
         join platform.question_def d on d.key = m.question_key and d.version = m.question_version
         where d.param_kind = 'playbook_item' order by d.key limit 1
       ),
       pv as (
         select v.sections from core.lead l
         join kb.playbook p on p.tenant_id = l.tenant_id and (p.product_id = l.product_id or p.product_id is null)
         join kb.playbook_version v on v.tenant_id = p.tenant_id and v.playbook_id = p.id and v.status = 'active'
         where l.id = $1 order by (p.product_id is null), p.id limit 1
       )
       select jp.id, s ->> 'title' as title
       from jp cross join tkey cross join pv
       cross join lateral jsonb_array_elements(pv.sections) with ordinality t(s, ord)
       where (jp.results -> tkey.key -> (s ->> 'key') ->> 'p')::double precision < 0.5
       order by t.ord limit 1`,
      [leadId],
    )
  ).rows[0];

  const points = (
    await tx.query<{ id: string; obstacle: BriefNote | null; points: BriefPoint[]; avoid: BriefNote | null }>(
      `select id, obstacle, points, avoid from ai.next_point where lead_id = $1 and for_round = $2 and is_current and mode = 'active'`,
      [leadId, roundNo],
    )
  ).rows[0];
  const plan = (
    await tx.query<{ id: string; control: boolean | null }>(
      `select id, (output ->> 'control')::boolean as control from ai.decision
       where kind = 'points.plan' and lead_id = $1 and (output ->> 'for_round')::int = $2
       order by created_at desc limit 1`,
      [leadId, roundNo],
    )
  ).rows[0];

  const input: BriefInput = {
    kind: roundNo === 1 ? 'first' : 'followup',
    lead: { id: leadId, formAnswers },
    campaign: campaign ? { id: campaign.id, name: campaign.name ?? '', creative: campaign.creative_summary } : null,
    analysis: analysis ? { id: analysis.id, situation: analysis.situation, strength: analysis.strength } : null,
    card,
    obstacleStats,
    tracks: tracks.map((t) => ({ playbookVersionId: t.playbookVersionId, obstacleKey: t.obstacleKey, label: t.label, statId: t.statId, rate: t.rate, n: t.n })),
    missed: missedRow ? { judgePassId: missedRow.id, label: missedRow.title } : null,
    points: points ? { id: points.id, obstacle: points.obstacle, items: points.points, avoid: points.avoid } : null,
    controlArm: plan?.control === true,
  };
  return { input, planDecisionId: plan?.id ?? null };
}

export async function buildBrief(tx: Tx, leadId: string, roundNo: number, now: Date): Promise<BuiltBrief | null> {
  const got = await collectBriefInput(tx, leadId, roundNo, now);
  if (!got) return null;
  const { input, planDecisionId } = got;
  const hash = inputHash({ template: TEMPLATE_VERSION, input });
  const same = await tx.query<{ id: string }>('select id from ai.brief where lead_id = $1 and round_no = $2 and input_hash = $3', [leadId, roundNo, hash]);
  if (same.rows[0]) {
    // 같은 입력의 판이 이미 있으면 그것을 현재 판으로 둔다(두 문장: 현재 판은 하나뿐이라는 유일 색인을 지나치지 않게).
    const id = same.rows[0].id;
    await tx.query('update ai.brief set is_current = false where lead_id = $1 and round_no = $2 and is_current and id <> $3', [leadId, roundNo, id]);
    await tx.query('update ai.brief set is_current = true where id = $1 and not is_current', [id]);
    return { id, created: false };
  }
  const content = renderBrief(input);
  const showPoints = content.focus !== null;
  await tx.query('update ai.brief set is_current = false where lead_id = $1 and round_no = $2 and is_current', [leadId, roundNo]);
  const r = await tx.query<{ id: string }>(
    `insert into ai.brief (tenant_id, lead_id, round_no, kind, template_version, content, input_hash, plan_decision_id, points_id, control_arm)
     values (app.tenant_id(), $1, $2, $3, $4, $5, $6, $7, $8, $9) returning id`,
    [leadId, roundNo, input.kind, TEMPLATE_VERSION, JSON.stringify(content), hash, planDecisionId, showPoints ? input.points!.id : null, input.controlArm],
  );
  return { id: r.rows[0]!.id, created: true };
}
