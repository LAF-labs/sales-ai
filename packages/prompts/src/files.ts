// prompts/ 폴더를 읽는다. 형식은 prompts/README.md에 있다. 읽기만 하고 고치지 않는다.
//   tasks/<이름>.md          첫 블록(```json)이 설정, 나머지가 시스템 프롬프트. 한 파일이 과제 여러 개를 맡을 수 있다
//   questions.json           판단 질문(키 → 정의)
//   question-sets.json       판단 묶음(키 → 등급, 질문 키 목록)
//   packs/<키>.json          업종 팩. 같은 이름의 <키>.layer.md가 있으면 그 글이 prompt_layer가 된다
// 모델 ID는 파일에 없다. 파일은 등급(tier)만 적고, 등록할 때 바깥의 모델 표가 등급을 모델로 바꾼다.
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

export interface TaskPrompt {
  readonly file: string; // prompts/ 기준 경로
  readonly tier: string;
  readonly tasks: ReadonlyArray<{ readonly taskKey: string; readonly params: Readonly<Record<string, unknown>> }>;
  readonly systemPrompt: string;
}

export interface QuestionDef {
  readonly key: string;
  readonly qtype: string;
  readonly instructions: string;
  readonly criteria: unknown;
  readonly paramKind: string | null;
  readonly riskClass: string;
  readonly defaultAccept: number;
}

export interface QuestionSetDef {
  readonly key: string;
  readonly tier: string;
  readonly questions: readonly string[];
}

export interface PackDef {
  readonly key: string;
  readonly title: string;
  readonly content: Readonly<Record<string, unknown>>; // prompt_layer 포함
}

export interface Registry {
  readonly tasks: readonly TaskPrompt[];
  readonly questions: readonly QuestionDef[];
  readonly sets: readonly QuestionSetDef[];
  readonly packs: readonly PackDef[];
}

export class RegistryError extends Error {}

// 줄바꿈을 \n으로, 앞뒤 빈칸을 없앤다. 같은 파일이면 어느 기기에서 읽어도 같은 바이트다.
export const normalizeText = (s: string): string => s.replace(/\r\n?/g, '\n').replace(/[ \t]+$/gm, '').trim();

const META = /^```json[^\n]*\n([\s\S]*?)\n```\n/;

export function parseTaskPrompt(file: string, raw: string): TaskPrompt {
  const text = raw.replace(/\r\n?/g, '\n');
  const m = META.exec(text);
  if (!m) throw new RegistryError(`${file}: 첫 줄에 설정 블록(\`\`\`json)이 없음`);
  let meta: unknown;
  try {
    meta = JSON.parse(m[1] ?? '');
  } catch {
    throw new RegistryError(`${file}: 설정 블록이 JSON이 아님`);
  }
  const o = meta as { tier?: unknown; tasks?: unknown };
  if (typeof o.tier !== 'string') throw new RegistryError(`${file}: tier가 없음`);
  if (o.tasks === null || typeof o.tasks !== 'object' || Array.isArray(o.tasks)) throw new RegistryError(`${file}: tasks가 객체가 아님`);
  const tasks = Object.entries(o.tasks as Record<string, unknown>).map(([taskKey, params]) => {
    if (params === null || typeof params !== 'object' || Array.isArray(params)) throw new RegistryError(`${file}: ${taskKey}의 설정이 객체가 아님`);
    return { taskKey, params: params as Record<string, unknown> };
  });
  return { file, tier: o.tier, tasks, systemPrompt: normalizeText(text.slice(m[0].length)) };
}

function readJson(path: string, file: string): unknown {
  try {
    return JSON.parse(readFileSync(path, 'utf8'));
  } catch {
    throw new RegistryError(`${file}: JSON을 읽을 수 없음`);
  }
}

function asObject(x: unknown, file: string): Record<string, unknown> {
  if (x === null || typeof x !== 'object' || Array.isArray(x)) throw new RegistryError(`${file}: 객체가 아님`);
  return x as Record<string, unknown>;
}

export function loadRegistry(root: string): Registry {
  const taskDir = join(root, 'tasks');
  const tasks = readdirSync(taskDir)
    .filter((n) => n.endsWith('.md'))
    .sort()
    .map((n) => parseTaskPrompt(`tasks/${n}`, readFileSync(join(taskDir, n), 'utf8')));

  const qs = asObject(readJson(join(root, 'questions.json'), 'questions.json'), 'questions.json');
  const questions = Object.entries(qs).map(([key, v]): QuestionDef => {
    const q = asObject(v, `questions.json: ${key}`);
    return {
      key,
      qtype: String(q['qtype'] ?? ''),
      instructions: normalizeText(String(q['instructions'] ?? '')),
      criteria: q['criteria'] ?? null,
      paramKind: typeof q['param_kind'] === 'string' ? q['param_kind'] : null,
      riskClass: String(q['risk_class'] ?? 'medium'),
      defaultAccept: typeof q['default_accept'] === 'number' ? q['default_accept'] : 0.9,
    };
  });

  const ss = asObject(readJson(join(root, 'question-sets.json'), 'question-sets.json'), 'question-sets.json');
  const sets = Object.entries(ss).map(([key, v]): QuestionSetDef => {
    const s = asObject(v, `question-sets.json: ${key}`);
    const members = Array.isArray(s['questions']) ? s['questions'].map(String) : [];
    return { key, tier: String(s['tier'] ?? ''), questions: members };
  });

  const packDir = join(root, 'packs');
  const packs = (existsSync(packDir) ? readdirSync(packDir) : [])
    .filter((n) => n.endsWith('.json'))
    .sort()
    .map((n): PackDef => {
      const key = n.slice(0, -'.json'.length);
      const body = asObject(readJson(join(packDir, n), `packs/${n}`), `packs/${n}`);
      const { title, ...rest } = body;
      if (typeof title !== 'string' || title.trim() === '') throw new RegistryError(`packs/${n}: title이 없음`);
      if ('prompt_layer' in rest) throw new RegistryError(`packs/${n}: prompt_layer는 ${key}.layer.md에 쓴다`);
      const layerPath = join(packDir, `${key}.layer.md`);
      const content = existsSync(layerPath) ? { ...rest, prompt_layer: normalizeText(readFileSync(layerPath, 'utf8')) } : rest;
      return { key, title: title.trim(), content };
    });

  return { tasks, questions, sets, packs };
}
