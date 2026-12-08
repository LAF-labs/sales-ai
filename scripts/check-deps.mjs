// 패키지 사이의 의존 규칙을 검사한다(docs/design/07-build-decisions.md 7장, 코드 구조 규칙).
//   1. 워크스페이스 패키지는 아래 LAYERS가 허락한 패키지만 import하고, package.json에 적어야 한다.
//   2. DB 드라이버(pg)는 packages/db만, AI 사업자 SDK는 packages/ai만 import한다.
//   3. packages/domain은 순수하다: node 내장 모듈, 시계, 난수를 쓰지 않는다(값은 인자로 받는다).
//   4. 시험 도우미(@sales-ai/db/testing)와 가짜 모델(@sales-ai/ai/fake)은 시험 파일만 import한다.
// 사용: node scripts/check-deps.mjs   (어기면 목록을 찍고 종료 코드 1)

import { readdirSync, readFileSync, statSync, existsSync } from 'node:fs';
import { join, relative } from 'node:path';

const ROOT = new URL('..', import.meta.url).pathname;
const PKG_DIR = join(ROOT, 'packages');

// 패키지 → import할 수 있는 워크스페이스 패키지. 여기 없는 패키지를 새로 만들면 검사가 실패한다.
const LAYERS = {
  contracts: [],
  domain: ['contracts'],
  db: ['contracts'],
  ai: ['contracts'],
  'analytics-gate': ['db', 'contracts'],
  pipeline: ['contracts', 'domain', 'db', 'ai'],
  prompts: ['contracts', 'db'],
  api: ['contracts', 'domain', 'db', 'ai', 'analytics-gate'],
};

// 시험 파일만 더 import할 수 있는 패키지(운영 코드는 쓰지 않는다). 파이프라인 시험은 실제 프롬프트를 등록해 쓴다.
const TEST_LAYERS = {
  pipeline: ['prompts'],
};

// 외부 모듈 → 그것을 import할 수 있는 패키지
const EXTERNAL_OWNERS = [
  { test: (m) => m === 'pg' || m.startsWith('pg/'), owners: ['db'], why: 'DB 드라이버는 packages/db만 쓴다' },
  { test: (m) => m.startsWith('@anthropic-ai/'), owners: ['ai'], why: 'AI 사업자 SDK는 packages/ai만 쓴다' },
  { test: (m) => m === 'libpg-query', owners: ['analytics-gate'], why: 'SQL 파서는 관문만 쓴다' },
  { test: (m) => m === 'zod' || m.startsWith('zod/'), owners: ['contracts'], why: '스키마는 packages/contracts 한 곳에서 만든다' },
];

// 순수 영역에서 쓰면 안 되는 것(글자 검사). 주석은 지우고 본다.
const IMPURE = [
  { re: /\bDate\.now\s*\(/, why: '시계(Date.now)' },
  { re: /\bnew\s+Date\s*\(\s*\)/, why: '시계(new Date())' },
  { re: /\bMath\.random\s*\(/, why: '난수(Math.random)' },
  { re: /\bperformance\.now\s*\(/, why: '시계(performance.now)' },
  { re: /\bprocess\./, why: '프로세스 상태(process.*)' },
  { re: /\bcrypto\.(randomUUID|getRandomValues)\s*\(/, why: '난수(crypto)' },
];

const IMPORT_RE = /(?:^|[^\w.])(?:import|export)\s+(?:type\s+)?(?:[\w*{}\s,]+\s+from\s+)?['"]([^'"]+)['"]|import\s*\(\s*['"]([^'"]+)['"]\s*\)/g;

function walk(dir) {
  if (!existsSync(dir)) return [];
  return readdirSync(dir).flatMap((name) => {
    if (name === 'node_modules') return [];
    const p = join(dir, name);
    return statSync(p).isDirectory() ? walk(p) : /\.(ts|mts|js|mjs)$/.test(name) ? [p] : [];
  });
}

const stripComments = (src) => src.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:'"`])\/\/.*$/gm, '$1');

const problems = [];
const packages = readdirSync(PKG_DIR).filter((n) => existsSync(join(PKG_DIR, n, 'package.json')));

for (const pkg of packages) {
  const manifest = JSON.parse(readFileSync(join(PKG_DIR, pkg, 'package.json'), 'utf8'));
  const declared = new Set([...Object.keys(manifest.dependencies ?? {}), ...Object.keys(manifest.devDependencies ?? {})]);
  if (!(pkg in LAYERS)) problems.push(`packages/${pkg}: LAYERS에 없는 패키지(scripts/check-deps.mjs에 자리를 정한다)`);
  const allowed = new Set(LAYERS[pkg] ?? []);

  for (const file of walk(join(PKG_DIR, pkg))) {
    const rel = relative(ROOT, file);
    const isTest = /\/test\//.test(rel) || /\.(test|int)\.ts$/.test(rel);
    const src = stripComments(readFileSync(file, 'utf8'));
    for (const m of src.matchAll(IMPORT_RE)) {
      const spec = m[1] ?? m[2];
      if (spec.startsWith('.')) {
        // 다른 패키지의 내부 파일로 상대 경로를 타고 들어가지 않는다.
        if (spec.includes('../../')) problems.push(`${rel}: 패키지 밖 상대 경로 import '${spec}'`);
        if (!isTest && /(^|\/)(testing|fake)(\.ts)?$/.test(spec)) problems.push(`${rel}: 시험 도우미를 운영 코드에서 import '${spec}'`);
        continue;
      }
      if (spec.startsWith('@sales-ai/')) {
        const [, name, sub] = spec.match(/^@sales-ai\/([^/]+)(?:\/(.+))?$/) ?? [];
        const ok = allowed.has(name) || name === pkg || (isTest && (TEST_LAYERS[pkg] ?? []).includes(name));
        if (!ok) problems.push(`${rel}: '${spec}' (${pkg}은 ${[...allowed].join(', ') || '아무것도'}만 import)`);
        if (!declared.has(`@sales-ai/${name}`)) problems.push(`${rel}: '${spec}'를 package.json에 적지 않음`);
        if ((sub === 'testing' || sub === 'fake') && !isTest) problems.push(`${rel}: 시험 도우미를 운영 코드에서 import '${spec}'`);
        continue;
      }
      const base = spec.startsWith('@') ? spec.split('/').slice(0, 2).join('/') : spec.split('/')[0];
      for (const rule of EXTERNAL_OWNERS) {
        if (rule.test(spec) && !rule.owners.includes(pkg)) problems.push(`${rel}: '${spec}' — ${rule.why}`);
      }
      if (pkg === 'domain' && !isTest) {
        // 순수 영역은 워크스페이스의 contracts 말고는 아무것도 import하지 않는다.
        problems.push(`${rel}: 순수 영역에서 '${spec}' import`);
      } else if (!spec.startsWith('node:') && !declared.has(base) && !declared.has(spec)) {
        problems.push(`${rel}: '${spec}'를 package.json에 적지 않음`);
      }
    }
    if (pkg === 'domain' && !isTest) {
      for (const { re, why } of IMPURE) if (re.test(src)) problems.push(`${rel}: 순수 영역에서 ${why} 사용`);
    }
  }
}

if (problems.length > 0) {
  console.error(`의존 규칙 위반 ${problems.length}건:\n` + problems.map((p) => `  - ${p}`).join('\n'));
  process.exit(1);
}
console.log(`의존 규칙 통과: 패키지 ${packages.length}개`);
