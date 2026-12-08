// 등록기: prompts/의 정의를 플랫폼 표에 초안(draft)으로 넣는다. 거래 하나로 하므로 중간에 실패하면 아무것도 남지 않는다.
//   - 같은 내용의 버전이 이미 있으면 그 버전을 쓴다(다시 돌려도 아무것도 바뀌지 않는다).
//   - 내용이 다르면 다음 번호로 새 버전을 만든다. 등록한 버전은 고치지 않는다(DB 트리거가 막는다).
//   - 상태는 늘 draft다. 그림자, 일부 적용, 전체 적용은 변경 관문(docs/design/05 6장)을 거쳐 따로 올린다.
// 모델 ID는 레포에 두지 않는다. 등급(tier) → 모델의 표를 바깥에서 받는다(prompts/models.example.json의 형식).
import type { PlatformDb, Tx } from '@sales-ai/db';
import type { Registry } from './files.ts';
import { TASK_OUTPUTS } from './outputs.ts';
import { validateRegistry } from './validate.ts';

export interface ModelRef {
  readonly provider: string;
  readonly model: string;
}
export type ModelMap = Readonly<Record<string, ModelRef>>;

export function parseModelMap(x: unknown): ModelMap {
  if (x === null || typeof x !== 'object' || Array.isArray(x)) throw new Error('모델 표는 {등급: {provider, model}} 객체다');
  const out: Record<string, ModelRef> = {};
  for (const [tier, v] of Object.entries(x as Record<string, unknown>)) {
    const r = v as { provider?: unknown; model?: unknown };
    if (typeof r?.provider !== 'string' || typeof r.model !== 'string' || r.provider === '' || r.model === '') {
      throw new Error(`모델 표의 ${tier}: provider와 model이 있어야 함`);
    }
    // 판단 모델과 생성 모델은 버전이 고정된 ID만 쓴다(CLAUDE.md). 움직이는 이름은 받지 않는다.
    if (/latest/i.test(r.model)) throw new Error(`모델 표의 ${tier}: 버전이 고정되지 않은 모델 이름(${r.model})`);
    out[tier] = { provider: r.provider, model: r.model };
  }
  return out;
}

export interface RegisteredItem {
  readonly kind: 'prompt' | 'question' | 'question_set' | 'pack';
  readonly key: string;
  readonly version: number;
  readonly id: string | null; // 질문과 팩은 (키, 버전)이 id다
  readonly created: boolean;
}

export interface RegisterReport {
  readonly items: readonly RegisteredItem[];
  readonly created: number;
}

async function lock(tx: Tx, table: string, key: string): Promise<void> {
  await tx.query('select pg_advisory_xact_lock(hashtext($1), hashtext($2))', [table, key]);
}

const json = (x: unknown) => JSON.stringify(x);

async function registerPrompt(tx: Tx, taskKey: string, ref: ModelRef, params: Readonly<Record<string, unknown>>, systemPrompt: string): Promise<RegisteredItem> {
  const schema = TASK_OUTPUTS[taskKey];
  await lock(tx, 'platform.prompt_version', taskKey);
  const same = await tx.query<{ id: string; version: number }>(
    `select id, version from platform.prompt_version
     where task_key = $1 and provider = $2 and model = $3 and params = $4::jsonb and system_prompt = $5
       and output_schema = $6::jsonb
     order by version limit 1`,
    [taskKey, ref.provider, ref.model, json(params), systemPrompt, json(schema)],
  );
  if (same.rows[0]) return { kind: 'prompt', key: taskKey, version: same.rows[0].version, id: same.rows[0].id, created: false };
  const r = await tx.query<{ id: string; version: number }>(
    `insert into platform.prompt_version (task_key, version, provider, model, params, system_prompt, output_schema, content_hash, status)
     values ($1, (select coalesce(max(version), 0) + 1 from platform.prompt_version where task_key = $1), $2, $3, $4, $5, $6, '', 'draft')
     returning id, version`,
    [taskKey, ref.provider, ref.model, json(params), systemPrompt, json(schema)],
  );
  return { kind: 'prompt', key: taskKey, version: r.rows[0]!.version, id: r.rows[0]!.id, created: true };
}

export async function registerAll(db: PlatformDb, reg: Registry, models: ModelMap): Promise<RegisterReport> {
  const problems = validateRegistry(reg);
  const tiers = new Set([...reg.tasks.map((t) => t.tier), ...reg.sets.map((s) => s.tier)]);
  for (const t of tiers) if (!models[t]) problems.push(`모델 표에 등급 ${t}가 없음`);
  if (problems.length > 0) throw new Error(`등록할 수 없음:\n  - ${problems.join('\n  - ')}`);

  return db.transaction(async (tx) => {
    const items: RegisteredItem[] = [];

    for (const t of reg.tasks) {
      for (const { taskKey, params } of t.tasks) items.push(await registerPrompt(tx, taskKey, models[t.tier]!, params, t.systemPrompt));
    }

    const qversion = new Map<string, number>();
    for (const q of reg.questions) {
      await lock(tx, 'platform.question_def', q.key);
      const args = [q.key, q.qtype, q.instructions, q.criteria === null ? null : json(q.criteria), q.paramKind, q.riskClass, q.defaultAccept];
      const same = await tx.query<{ version: number }>(
        `select version from platform.question_def
         where key = $1 and qtype = $2 and instructions = $3 and criteria is not distinct from $4::jsonb
           and param_kind is not distinct from $5 and risk_class = $6 and default_accept = $7::real and state_spec = '{}'
         order by version limit 1`,
        args,
      );
      let version = same.rows[0]?.version;
      if (version === undefined) {
        const r = await tx.query<{ version: number }>(
          `insert into platform.question_def (key, version, qtype, instructions, criteria, param_kind, risk_class, default_accept, status)
           values ($1, (select coalesce(max(version), 0) + 1 from platform.question_def where key = $1), $2, $3, $4, $5, $6, $7, 'draft')
           returning version`,
          args,
        );
        version = r.rows[0]!.version;
        items.push({ kind: 'question', key: q.key, version, id: null, created: true });
      } else {
        items.push({ kind: 'question', key: q.key, version, id: null, created: false });
      }
      qversion.set(q.key, version);
    }

    for (const s of reg.sets) {
      await lock(tx, 'platform.question_set', s.key);
      const model = models[s.tier]!.model;
      const members = [...s.questions].sort().map((k) => [k, qversion.get(k)!] as const);
      const same = await tx.query<{ id: string; version: number }>(
        `select s.id, s.version from platform.question_set s
         where s.key = $1 and s.model = $2
           and (select coalesce(jsonb_agg(jsonb_build_array(m.question_key, m.question_version) order by m.question_key), '[]')
                from platform.question_set_member m where m.set_id = s.id) = $3::jsonb
         order by s.version limit 1`,
        [s.key, model, json(members)],
      );
      if (same.rows[0]) {
        items.push({ kind: 'question_set', key: s.key, version: same.rows[0].version, id: same.rows[0].id, created: false });
        continue;
      }
      const r = await tx.query<{ id: string; version: number }>(
        `insert into platform.question_set (key, version, model, status)
         values ($1, (select coalesce(max(version), 0) + 1 from platform.question_set where key = $1), $2, 'draft')
         returning id, version`,
        [s.key, model],
      );
      const set = r.rows[0]!;
      for (const [k, v] of members) {
        await tx.query('insert into platform.question_set_member (set_id, question_key, question_version) values ($1, $2, $3)', [set.id, k, v]);
      }
      items.push({ kind: 'question_set', key: s.key, version: set.version, id: set.id, created: true });
    }

    for (const p of reg.packs) {
      await lock(tx, 'platform.industry_pack', p.key);
      const same = await tx.query<{ version: number }>(
        'select version from platform.industry_pack where key = $1 and title = $2 and content = $3::jsonb order by version limit 1',
        [p.key, p.title, json(p.content)],
      );
      if (same.rows[0]) {
        items.push({ kind: 'pack', key: p.key, version: same.rows[0].version, id: null, created: false });
        continue;
      }
      const r = await tx.query<{ version: number }>(
        `insert into platform.industry_pack (key, version, title, content, status)
         values ($1, (select coalesce(max(version), 0) + 1 from platform.industry_pack where key = $1), $2, $3, 'draft')
         returning version`,
        [p.key, p.title, json(p.content)],
      );
      items.push({ kind: 'pack', key: p.key, version: r.rows[0]!.version, id: null, created: true });
    }

    return { items, created: items.filter((i) => i.created).length };
  });
}
