# sales-ai

전화로 판매하는 회사를 위한 AI 영업 지원 서비스. 광고로 들어온 문의를 영업사원에게 배정하고, 통화 전 브리프를 만들고, 통화를 글로 바꿔 요약하고, 다음 통화의 시점과 내용을 권장한다.

현재 상태: **설계 단계**. 응용 코드는 아직 없다. 설계 문서와, 로컬에서 실행해 검증한 DB 스키마가 있다.

## 읽는 순서

| 문서 | 내용 |
|---|---|
| [docs/design/00-overview.md](docs/design/00-overview.md) | 제품, 바꿀 수 없는 요구사항, 설계 원칙, 용어, 단계 |
| [docs/design/01-architecture.md](docs/design/01-architecture.md) | 구성 요소, 처리 흐름, 고객사 격리, 권한, 통화 녹음 수집, 확장 |
| [docs/design/02-data-model.md](docs/design/02-data-model.md) | 스키마 지도, 테이블 규칙, 열람 범위, 암호화, 보존과 삭제 |
| [docs/design/03-ai-layer.md](docs/design/03-ai-layer.md) | 전사, 민감 정보 가림, 요약, 라벨링, 판단(Jev), 재통화 권장, 브리프, 관리자 질의 |
| [docs/design/04-knowledge-loop.md](docs/design/04-knowledge-loop.md) | 영업 지식과 리더 승인 기반의 개선 루프 |
| [docs/design/05-evaluation.md](docs/design/05-evaluation.md) | 단계별 지표, 정답 라벨, 기준값 보정, 올리는 관문 |
| [docs/design/06-open-decisions.md](docs/design/06-open-decisions.md) | 결정이 필요한 항목, 가정, 하지 않기로 한 것 |
| [docs/design/07-build-decisions.md](docs/design/07-build-decisions.md) | 검토를 통과한 영역의 구현 결정(후보 비교와 근거 숫자) |
| [docs/design/08-pipeline-and-loop-decisions.md](docs/design/08-pipeline-and-loop-decisions.md) | 통화 파이프라인, 브리프, 모델 배정, 통화 목록, 개선 루프, 업종 초기값, 광고 피드백의 구현 결정 |
| [prompts/](prompts/README.md) | 모델 지시문, 판단 질문, 업종 팩의 원본과 등록 규칙 |
| [docs/adr/](docs/adr/) | 큰 결정의 기록 |

## DB 스키마

```
db/schema/   010 기반(역할, 서명된 컨텍스트, RLS 도우미) → 020 플랫폼 → 025 작업 큐 → 030 조직과 설정 → 040 지식
             → 050 영업 업무 → 060 AI 기록 → 070 반입 구역 → 080 분석 뷰 → 090 규칙 검사
             → 100 온톨로지 통계 → 110 고객 카드 → 120 다음 통화 시점과 작업 목록
             → 130 모델 경로표와 단계 기록 → 140 통화 분류와 모델 배치 → 150 짚을 포인트와 브리프
             → 160 업종 집계 초기값 → 170 통화 목록 → 180 광고 피드백 → 190 주간 개선 후보 → 200 업종 팩 복사
db/tests/    격리, 통계, 카드, 일정, 작업 큐, 경로표, 브리프, 업종 초기값, 통화 목록, 개선 루프, 통화 분류, 업종 팩 시험과 변이 검사
```

## 응용 코드

```
packages/contracts       스키마의 한 곳(zod): 모델 출력 계약, 시점 칸, 브리프 형식
packages/domain          순수 함수: 가림, 숫자 읽기, 대조, 통화 라벨, 포인트 계획, 브리프 템플릿, 변경 관문
packages/db              DB 접근의 유일한 문. 서명된 컨텍스트를 건 거래(withTenant, withAnalytics), 작업 큐, 필드 암호화
packages/ai              모델 SDK의 유일한 자리: 요청 만들기(캐시 구획), 응답 해석, 원가, 판단 모델 계약, 가짜 모델
packages/pipeline        통화 파이프라인: 단계 러너, 단계들, 짚을 포인트(실시간·배치), 브리프 빌더, 워커
packages/analytics-gate  모델이 쓴 SQL의 관문(실제 파서, 허용목록, 감싼 뒤 다시 읽기)과 실행기
packages/prompts         prompts/ 파일의 읽기, 검사, 등록(모두 초안으로, 거래 하나)
prompts/                 과제 프롬프트, 판단 질문과 묶음, 업종 팩(모델 ID 없이 등급만)
scripts/check-deps.mjs   패키지 사이 의존 규칙(DB 드라이버와 AI SDK의 자리, 순수 영역)
```

Node 22.18 이상(TypeScript를 그대로 실행한다):

```bash
npm ci
npm run typecheck && npm run check:deps && npm run check:prompts && npm test
PG_BIN=/usr/lib/postgresql/16/bin npm run test:int   # 임시 DB를 띄워 통합 시험
```

검증(PostgreSQL 16 이상의 서버 실행 파일이 필요하다. root로는 실행되지 않는다):

```bash
PG_BIN=/usr/lib/postgresql/16/bin db/tests/run.sh             # 임시 DB에 스키마 적용 + 격리 테스트
PG_BIN=/usr/lib/postgresql/16/bin db/tests/mutation_check.sh  # 규칙을 일부러 깨서 테스트가 잡는지 확인
```

## 이 레포는 공개다

고객사나 파트너의 이름, 받은 데이터, 실제 통화 내용, 키와 비밀번호를 올리지 않는다. 예시는 모두 지어낸 것만 쓴다.
