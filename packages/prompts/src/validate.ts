// 등록하기 전의 검사. 문제를 모두 모아 돌려준다(하나라도 있으면 등록하지 않는다).
// 형식 검사와 함께 공개 레포 규칙(CLAUDE.md)을 글에서 확인한다: 모델 ID, 전화번호, 전자우편 주소를 쓰지 않는다.
import type { Registry } from './files.ts';
import { TASK_OUTPUTS } from './outputs.ts';

const PARAM_KEYS = new Set(['max_tokens', 'effort', 'server_fallback']);
const EFFORTS = new Set(['low', 'medium', 'high', 'xhigh', 'max']);
const QTYPES = new Set(['noul', 'choice', 'score']);
const PARAM_KINDS = new Set(['concept', 'playbook_item']);
const RISKS = new Set(['low', 'medium', 'high']);
const CTYPES = new Set(['objection', 'need', 'buying_signal', 'persona', 'topic', 'competitor', 'talk_track', 'outcome_reason']);
const ENTITIES = new Set(['lead', 'contact']);
const DTYPES = new Set(['text', 'number', 'boolean', 'date', 'select', 'multiselect']);
const POLICY_KEYS = new Set(['max_rounds', 'min_gap', 'max_gap', 'default_gaps', 'call_hours', 'auto_close_after', 'min_attempts', 'retry_gaps']);
const PRIOR_KEYS = new Set(['connect_rate', 'won_rate', 'advanced_rate']);
const KEY = /^[a-z][a-z0-9_]{0,40}$/;
const CONCEPT_KEY = /^[a-z][a-z0-9_]{0,60}$/;
const TIER = /^[a-z][a-z0-9_]{0,30}$/;
const MAX_FACTS = 30; // core.custom_field_fact_cap과 같다
// 질문 자체를 부정하는 꼴: "Didn't ...", "Did the customer not ..."(조동사 뒤 두 낱말 안의 not).
// "ask not to be called"처럼 고객이 한 말을 옮긴 not은 질문의 부정이 아니므로 잡지 않는다.
const NEGATED = /\b(?:didn't|wasn't|weren't|isn't|aren't|doesn't|don't|hasn't|haven't)\b|^(?:did|does|do|was|were|is|are|has|have|had)\s+(?:\S+\s+){0,2}not\b/i;

// 공개 레포에 올리면 안 되는 것처럼 보이는 글
const FORBIDDEN: ReadonlyArray<{ re: RegExp; why: string }> = [
  { re: /\b(claude|gpt|gemini|llama|mistral|jev)-[a-z0-9][a-z0-9.-]*/i, why: '모델 ID(모델 표에서 등급으로 넣는다)' },
  { re: /\b01[016789][-. ]?\d{3,4}[-. ]?\d{4}\b|\b0\d{1,2}-\d{3,4}-\d{4}\b/, why: '전화번호처럼 보이는 글' },
  { re: /[\w.+-]+@[\w-]+\.[\w.]+/, why: '전자우편 주소' },
];

function lint(where: string, text: string, problems: string[]): void {
  for (const f of FORBIDDEN) if (f.re.test(text)) problems.push(`${where}: ${f.why}`);
}

const isObj = (x: unknown): x is Record<string, unknown> => x !== null && typeof x === 'object' && !Array.isArray(x);

export function validateRegistry(reg: Registry): string[] {
  const problems: string[] = [];

  // 과제 프롬프트
  const seen = new Map<string, string>();
  for (const t of reg.tasks) {
    if (!TIER.test(t.tier)) problems.push(`${t.file}: tier 형식이 틀림`);
    if (t.systemPrompt.length < 200) problems.push(`${t.file}: 시스템 프롬프트가 너무 짧음`);
    if (t.tasks.length === 0) problems.push(`${t.file}: 맡은 과제가 없음`);
    lint(t.file, t.systemPrompt, problems);
    for (const { taskKey, params } of t.tasks) {
      if (!(taskKey in TASK_OUTPUTS)) problems.push(`${t.file}: 출력 계약이 없는 과제 ${taskKey}(prompts 패키지의 TASK_OUTPUTS)`);
      const prev = seen.get(taskKey);
      if (prev) problems.push(`${t.file}: ${taskKey}가 ${prev}에도 있음`);
      seen.set(taskKey, t.file);
      for (const k of Object.keys(params)) if (!PARAM_KEYS.has(k)) problems.push(`${t.file}: ${taskKey}의 모르는 설정 ${k}`);
      const max = params['max_tokens'];
      if (typeof max !== 'number' || !Number.isInteger(max) || max <= 0) problems.push(`${t.file}: ${taskKey}의 max_tokens가 양의 정수가 아님`);
      const effort = params['effort'];
      if (effort !== undefined && (typeof effort !== 'string' || !EFFORTS.has(effort))) problems.push(`${t.file}: ${taskKey}의 effort가 틀림`);
    }
  }
  for (const k of Object.keys(TASK_OUTPUTS)) if (!seen.has(k)) problems.push(`tasks/: ${k}의 프롬프트 파일이 없음`);

  // 판단 질문과 묶음
  const qkeys = new Set(reg.questions.map((q) => q.key));
  for (const q of reg.questions) {
    const at = `questions.json: ${q.key}`;
    if (!/^[a-z][a-z0-9_.]{0,60}$/.test(q.key)) problems.push(`${at}: 키 형식이 틀림`);
    if (!QTYPES.has(q.qtype)) problems.push(`${at}: qtype이 틀림`);
    if (q.qtype !== 'noul' && !isObj(q.criteria)) problems.push(`${at}: choice와 score는 criteria가 있어야 함`);
    if (q.paramKind !== null && !PARAM_KINDS.has(q.paramKind)) problems.push(`${at}: param_kind가 틀림`);
    if (q.paramKind !== null && !q.instructions.includes('{label}')) problems.push(`${at}: 틀 질문에 {label} 자리가 없음`);
    if (q.paramKind === null && /\{(label|description)\}/.test(q.instructions)) problems.push(`${at}: 틀 질문이 아닌데 이름표 자리가 있음`);
    if (!RISKS.has(q.riskClass)) problems.push(`${at}: risk_class가 틀림`);
    if (!(q.defaultAccept >= 0.5 && q.defaultAccept <= 1)) problems.push(`${at}: default_accept는 0.5~1`);
    if (/[가-힣]/.test(q.instructions)) problems.push(`${at}: 판단 질문의 지시문은 영어로 쓴다(docs/design/03 4.3)`);
    if (NEGATED.test(q.instructions)) {
      problems.push(`${at}: 부정문 질문(docs/design/03 4.3의 6)`);
    }
    lint(at, q.instructions, problems);
  }
  for (const s of reg.sets) {
    const at = `question-sets.json: ${s.key}`;
    if (!TIER.test(s.tier)) problems.push(`${at}: tier 형식이 틀림`);
    if (s.questions.length === 0) problems.push(`${at}: 질문이 없음`);
    if (new Set(s.questions).size !== s.questions.length) problems.push(`${at}: 같은 질문이 두 번`);
    for (const k of s.questions) if (!qkeys.has(k)) problems.push(`${at}: 없는 질문 ${k}`);
  }

  // 업종 팩
  for (const p of reg.packs) {
    const at = `packs/${p.key}`;
    if (!KEY.test(p.key)) problems.push(`${at}: 팩 키 형식이 틀림`);
    const c = p.content;
    const layer = c['prompt_layer'];
    if (typeof layer !== 'string' || layer.length < 100) problems.push(`${at}: prompt_layer(${p.key}.layer.md)가 없거나 너무 짧음`);
    else lint(`${at}.layer.md`, layer, problems);
    lint(`${at}.json`, JSON.stringify(c), problems);
    const priors = c['priors'];
    if (priors !== undefined) {
      if (!isObj(priors)) problems.push(`${at}: priors가 객체가 아님`);
      else
        for (const [k, v] of Object.entries(priors)) {
          if (!PRIOR_KEYS.has(k)) problems.push(`${at}: 모르는 초기값 ${k}`);
          if (typeof v !== 'number' || v < 0 || v > 1) problems.push(`${at}: 초기값 ${k}는 0~1`);
        }
    }
    const concepts = Array.isArray(c['concepts']) ? (c['concepts'] as unknown[]) : [];
    const ckeys = new Set<string>();
    for (const x of concepts) {
      if (!isObj(x)) { problems.push(`${at}: 개념이 객체가 아님`); continue; }
      const key = String(x['key']);
      if (!CONCEPT_KEY.test(key)) problems.push(`${at}: 개념 키 형식이 틀림 ${key}`);
      if (ckeys.has(key)) problems.push(`${at}: 개념 키가 겹침 ${key}`);
      ckeys.add(key);
      if (!CTYPES.has(String(x['ctype']))) problems.push(`${at}: 개념 ${key}의 ctype이 틀림`);
      if (typeof x['label'] !== 'string' || x['label'] === '') problems.push(`${at}: 개념 ${key}의 label이 없음`);
      if (typeof x['description'] !== 'string' || x['description'].length < 10) problems.push(`${at}: 개념 ${key}의 description(판단 기준)이 없거나 짧음`);
    }
    const fields = Array.isArray(c['fields']) ? (c['fields'] as unknown[]) : [];
    const fkeys = new Set<string>();
    let facts = 0;
    for (const x of fields) {
      if (!isObj(x)) { problems.push(`${at}: 항목이 객체가 아님`); continue; }
      const key = String(x['key']);
      if (!KEY.test(key)) problems.push(`${at}: 항목 키 형식이 틀림 ${key}`);
      if (fkeys.has(key)) problems.push(`${at}: 항목 키가 겹침 ${key}`);
      fkeys.add(key);
      if (!ENTITIES.has(String(x['entity']))) problems.push(`${at}: 항목 ${key}의 entity는 lead 또는 contact`);
      const dtype = String(x['dtype']);
      if (!DTYPES.has(dtype)) problems.push(`${at}: 항목 ${key}의 dtype이 틀림`);
      if ((dtype === 'select' || dtype === 'multiselect') && !Array.isArray(x['options'])) problems.push(`${at}: 항목 ${key}에 options가 없음`);
      if (x['extract_from_calls'] === true) {
        facts++;
        if (typeof x['description'] !== 'string' || x['description'].length < 5) problems.push(`${at}: 사실 항목 ${key}의 description(추출 기준)이 없음`);
      }
    }
    if (facts > MAX_FACTS) problems.push(`${at}: 사실 항목이 ${MAX_FACTS}개를 넘음`);
    const pb = c['playbook'];
    if (pb !== undefined) {
      const sections = isObj(pb) && Array.isArray(pb['sections']) ? (pb['sections'] as unknown[]) : null;
      if (!isObj(pb) || typeof pb['name'] !== 'string' || sections === null) problems.push(`${at}: playbook은 {name, sections}`);
      const skeys = new Set<string>();
      for (const x of sections ?? []) {
        if (!isObj(x)) { problems.push(`${at}: 플레이북 항목이 객체가 아님`); continue; }
        const key = String(x['key']);
        if (!KEY.test(key) || skeys.has(key)) problems.push(`${at}: 플레이북 항목 키가 틀리거나 겹침 ${key}`);
        skeys.add(key);
        if (typeof x['title'] !== 'string' || typeof x['body'] !== 'string' || x['body'].length < 10) problems.push(`${at}: 플레이북 항목 ${key}의 title, body`);
        for (const k of Array.isArray(x['concepts']) ? x['concepts'] : []) if (!ckeys.has(String(k))) problems.push(`${at}: 플레이북 항목 ${key}이 없는 개념 ${String(k)}을 가리킴`);
      }
    }
    const pol = c['follow_up_policy'];
    if (pol !== undefined) {
      if (!isObj(pol)) problems.push(`${at}: follow_up_policy가 객체가 아님`);
      else for (const k of Object.keys(pol)) if (!POLICY_KEYS.has(k)) problems.push(`${at}: 모르는 정책 값 ${k}`);
    }
    for (const k of Object.keys(c)) {
      if (!['prompt_layer', 'priors', 'concepts', 'fields', 'playbook', 'follow_up_policy'].includes(k)) problems.push(`${at}: 모르는 키 ${k}`);
    }
  }
  return problems;
}
