// 단계들이 읽는 것. 모두 그 고객사의 시스템 컨텍스트 거래 안에서 읽는다(RLS가 고객사를 거른다).
import type { FactDef, KnownPii } from '@sales-ai/domain';
import type { FieldCipher, Tx } from '@sales-ai/db';
import { hex, inputHash } from './hash.ts';

export interface CallInfo {
  readonly id: string;
  readonly tenantId: string;
  readonly leadId: string;
  readonly contactId: string;
  readonly membershipId: string;
  readonly direction: 'outbound' | 'inbound';
  readonly startedAt: Date;
  readonly endedAt: Date | null;
  readonly talkSeconds: number | null;
  readonly connected: boolean | null;
  readonly roundNo: number | null;
  readonly leadStatus: string;
  readonly roundCount: number;
  readonly timeZone: string;
}

export async function loadCall(tx: Tx, callId: string): Promise<CallInfo | null> {
  const r = await tx.query<{
    id: string;
    tenant_id: string;
    lead_id: string;
    contact_id: string;
    membership_id: string;
    direction: CallInfo['direction'];
    started_at: Date;
    ended_at: Date | null;
    talk_seconds: number | null;
    connected: boolean | null;
    round_no: number | null;
    lead_status: string;
    round_count: number;
    timezone: string;
  }>(
    `select k.id, k.tenant_id, k.lead_id, l.contact_id, k.membership_id, k.direction, k.started_at, k.ended_at,
            k.talk_seconds, k.connected, k.round_no, l.status as lead_status, l.round_count, t.timezone
     from core.call k
     join core.lead l on l.tenant_id = k.tenant_id and l.id = k.lead_id
     join platform.tenant t on t.id = k.tenant_id
     where k.id = $1`,
    [callId],
  );
  const x = r.rows[0];
  if (!x) return null;
  return {
    id: x.id,
    tenantId: x.tenant_id,
    leadId: x.lead_id,
    contactId: x.contact_id,
    membershipId: x.membership_id,
    direction: x.direction,
    startedAt: x.started_at,
    endedAt: x.ended_at,
    talkSeconds: x.talk_seconds,
    connected: x.connected,
    roundNo: x.round_no,
    leadStatus: x.lead_status,
    roundCount: x.round_count,
    timeZone: x.timezone,
  };
}

export interface UploadInfo {
  readonly id: string;
  readonly objectKey: string;
  readonly sha256: string | null;
  readonly status: string;
  readonly deleted: boolean;
}

// 그 통화의 가장 최근 녹음 기록.
export async function loadUpload(tx: Tx, callId: string): Promise<UploadInfo | null> {
  const r = await tx.query<{ id: string; object_key: string; sha256: Buffer | null; status: string; deleted_at: Date | null }>(
    `select id, object_key, sha256, status, deleted_at from core.recording_upload
     where call_id = $1 and status in ('uploaded', 'transcribed', 'deleted') order by created_at desc limit 1`,
    [callId],
  );
  const x = r.rows[0];
  return x ? { id: x.id, objectKey: x.object_key, sha256: x.sha256?.toString('hex') ?? null, status: x.status, deleted: x.deleted_at !== null } : null;
}

// 가림에 쓸 알고 있는 개인정보: 연락처의 이름과 번호. 복호화한 값은 이 거래의 메모리에만 있다.
export async function loadKnownPii(tx: Tx, cipher: FieldCipher, tenantId: string, contactId: string): Promise<KnownPii> {
  const r = await tx.query<{ name_enc: Buffer | null; phone_enc: Buffer | null }>(
    'select name_enc, phone_enc from core.contact where id = $1',
    [contactId],
  );
  const x = r.rows[0];
  return {
    names: x?.name_enc ? [cipher.openText(tenantId, 'contact.name', x.name_enc)] : [],
    phones: x?.phone_enc ? [cipher.openText(tenantId, 'contact.phone', x.phone_enc)] : [],
  };
}

export interface ConceptInfo {
  readonly id: string;
  readonly key: string;
  readonly ctype: string;
  readonly label: string;
  readonly description: string;
  readonly status: 'active' | 'dormant';
}

// 쓰는 개념(active, dormant). 프롬프트의 개념 목록과 같은 순서(id)다.
export async function loadConcepts(tx: Tx): Promise<ConceptInfo[]> {
  const r = await tx.query<{ id: string; key: string; ctype: string; label: string; description: string; status: ConceptInfo['status'] }>(
    `select id, key, ctype, label, description, status from kb.concept where status in ('active', 'dormant') order by id`,
  );
  return r.rows;
}

export async function loadFactDefs(tx: Tx): Promise<FactDef[]> {
  const r = await tx.query<{ key: string; dtype: FactDef['dtype'] }>(
    `select key, dtype from core.custom_field_def where extract_from_calls and status = 'active' order by id`,
  );
  return r.rows;
}

export interface QuestionSetInfo {
  readonly id: string;
  readonly key: string;
  readonly version: number;
  readonly model: string;
  readonly questions: ReadonlyArray<{ key: string; version: number; instructions: string; paramKind: 'concept' | 'playbook_item' | null }>;
}

// 판단 묶음: active 하나와(있으면) shadow 하나. shadow는 결과를 쓰지 않고 비교에만 남긴다.
export async function loadQuestionSets(tx: Tx, key: string): Promise<{ active: QuestionSetInfo | null; shadow: QuestionSetInfo | null }> {
  const sets = await tx.query<{ id: string; key: string; version: number; model: string; status: string }>(
    `select id, key, version, model, status from platform.question_set where key = $1 and status in ('active', 'shadow')
     order by version desc`,
    [key],
  );
  const out: { active: QuestionSetInfo | null; shadow: QuestionSetInfo | null } = { active: null, shadow: null };
  for (const s of sets.rows) {
    const slot = s.status === 'active' ? 'active' : 'shadow';
    if (out[slot]) continue;
    const q = await tx.query<{ key: string; version: number; instructions: string; param_kind: 'concept' | 'playbook_item' | null }>(
      `select d.key, d.version, d.instructions, d.param_kind
       from platform.question_set_member m
       join platform.question_def d on d.key = m.question_key and d.version = m.question_version
       where m.set_id = $1 order by d.key`,
      [s.id],
    );
    out[slot] = {
      id: s.id,
      key: s.key,
      version: s.version,
      model: s.model,
      questions: q.rows.map((x) => ({ key: x.key, version: x.version, instructions: x.instructions, paramKind: x.param_kind })),
    };
  }
  return out;
}

export interface CardInfo {
  readonly card: Record<string, unknown>;
  readonly hash: string; // 입력 해시에 넣는 카드 지문
}

// 지금의 카드(저장된 판). 다음 통화를 준비할 때(짚을 포인트) 쓴다.
export async function loadCard(tx: Tx, contactId: string): Promise<CardInfo | null> {
  const r = await tx.query<{ card: Record<string, unknown>; content_hash: Buffer }>(
    'select card, content_hash from ai.customer_card where contact_id = $1',
    [contactId],
  );
  const x = r.rows[0];
  return x ? { card: x.card, hash: x.content_hash.toString('hex') } : null;
}

// 통화를 읽을 때의 카드: 그 통화가 시작되기 전의 원천으로 계산한다(저장하지 않는다).
// 이 통화의 결과가 카드에 들어간 뒤 다시 돌려도 입력이 같아 모델을 다시 부르지 않고, 나중 통화의 내용이 섞이지 않는다.
export async function loadCardBefore(tx: Tx, contactId: string, before: Date): Promise<CardInfo | null> {
  const r = await tx.query<{ card: Record<string, unknown> | null }>('select ai.build_customer_card($1, $2) as card', [contactId, before]);
  const card = r.rows[0]?.card;
  return card ? { card, hash: hex(inputHash(card)) } : null;
}

// 개념별 Haiku 후보의 보정 정밀도. 사람의 수정과 비교한 보정 표가 생기면 여기서 읽는다. 그 전에는 빈 값(기본값 0.6).
export async function loadHaikuPrecision(_tx: Tx): Promise<Record<string, number>> {
  return {};
}

export interface PlaybookItem {
  readonly key: string;
  readonly title: string;
  readonly body: string; // 판단 질문의 기준 문구로 쓴다(300자까지)
}

// 문의의 상품 플레이북(없으면 고객사 공통)의 active 버전 항목. 판단 묶음의 플레이북 틀 질문이 항목마다 한 번 묻는다.
export async function loadPlaybook(tx: Tx, leadId: string): Promise<{ versionId: string; items: PlaybookItem[] } | null> {
  const r = await tx.query<{ id: string; sections: unknown }>(
    `select v.id, v.sections
     from core.lead l
     join kb.playbook p on p.tenant_id = l.tenant_id and (p.product_id = l.product_id or p.product_id is null)
     join kb.playbook_version v on v.tenant_id = p.tenant_id and v.playbook_id = p.id and v.status = 'active'
     where l.id = $1
     order by (p.product_id is null), p.id limit 1`,
    [leadId],
  );
  const x = r.rows[0];
  if (!x) return null;
  const items = Array.isArray(x.sections)
    ? x.sections.flatMap((s: unknown) => {
        const o = s as { key?: unknown; title?: unknown; body?: unknown };
        if (typeof o.key !== 'string' || typeof o.title !== 'string') return [];
        const body = typeof o.body === 'string' ? [...o.body.replace(/\s+/g, ' ').trim()].slice(0, 300).join('') : '';
        return [{ key: o.key, title: o.title, body }];
      })
    : [];
  return { versionId: x.id, items };
}
