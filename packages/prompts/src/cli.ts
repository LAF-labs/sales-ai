// 프롬프트 등록기의 명령.
//   node packages/prompts/src/cli.ts check                     파일을 읽고 검사만 한다(CI의 단위 시험도 같은 검사를 한다)
//   node packages/prompts/src/cli.ts register --models <파일>  검사한 뒤 초안으로 등록한다
// 등록은 app_platform 로그인으로 한다: 환경 변수 SALES_AI_PLATFORM_DB_URL. 모델 표는 레포 밖의 파일이다.
// 결과는 키와 버전만 찍는다(프롬프트 본문은 찍지 않는다).
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { PlatformDb } from '@sales-ai/db';
import { loadRegistry } from './files.ts';
import { parseModelMap, registerAll } from './register.ts';
import { validateRegistry } from './validate.ts';

const ROOT = new URL('../../..', import.meta.url).pathname;

function arg(name: string): string | undefined {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : undefined;
}

async function main(): Promise<number> {
  const cmd = process.argv[2];
  const dir = arg('--dir') ?? join(ROOT, 'prompts');
  const reg = loadRegistry(dir);
  if (cmd === 'check') {
    const problems = validateRegistry(reg);
    if (problems.length > 0) {
      console.error(`프롬프트 검사 실패 ${problems.length}건:\n` + problems.map((p) => `  - ${p}`).join('\n'));
      return 1;
    }
    console.log(`프롬프트 검사 통과: 과제 파일 ${reg.tasks.length}, 질문 ${reg.questions.length}, 묶음 ${reg.sets.length}, 팩 ${reg.packs.length}`);
    return 0;
  }
  if (cmd === 'register') {
    const modelsPath = arg('--models');
    const url = process.env['SALES_AI_PLATFORM_DB_URL'];
    if (!modelsPath || !url) {
      console.error('사용: SALES_AI_PLATFORM_DB_URL=... node packages/prompts/src/cli.ts register --models <모델 표 파일>');
      return 2;
    }
    const models = parseModelMap(JSON.parse(readFileSync(modelsPath, 'utf8')));
    const db = new PlatformDb({ connectionString: url });
    try {
      const report = await registerAll(db, reg, models);
      for (const i of report.items) console.log(`${i.created ? 'new ' : 'same'} ${i.kind} ${i.key} v${i.version}`);
      console.log(`새 버전 ${report.created}개(모두 draft)`);
      return 0;
    } finally {
      await db.close();
    }
  }
  console.error('사용: cli.ts check | register --models <파일>');
  return 2;
}

process.exitCode = await main();
