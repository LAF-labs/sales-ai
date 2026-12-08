# 02. 데이터 모델

스키마의 원본은 [`db/schema/`](../../db/schema/)의 SQL이다. 이 문서는 그 구조와 이유를 설명한다. 스키마는 PostgreSQL 16에서 실행해 격리 테스트를 통과한 상태다(`db/tests/run.sh`).

## 1. 스키마 지도

| 스키마 | 담는 것 | 고객사 격리 | 접근 역할 |
|---|---|---|---|
| `platform` | 운영 파트너, 고객사, 계정, 운영자 권한, 업종 기본 지식, 프롬프트와 판단 질문 정의, 수신 경로, 사용량 | 해당 없음(고객 대화와 개인정보를 두지 않는다) | `app_platform`. `app_rw`는 자기 고객사 한 줄과 정의 테이블만 읽는다. |
| `core` | 구성원, 상품, 설정, 연락처, 문의, 통화, 전사, 재통화, 성과, 감사 기록 | RLS 강제 | `app_rw` |
| `ai` | 모델 호출 기록, 통화 분석, 판단, 관찰, 브리프, 사람의 수정, 정답 라벨, 기준값, 관리자 채팅 | RLS 강제 | `app_rw` |
| `kb` | 개념, 개념 간 관계, 플레이북, 교훈, 개선안, 실험 | RLS 강제 | `app_rw` |
| `intake` | 초기 데이터 반입용 원본과 분류 규칙 | 반입 작업 전용 구역 | `app_maint`만 |
| `analytics` | 관리자 분석과 AI 질의가 읽는 뷰 | 기본 테이블의 RLS가 그대로 적용 | `app_analytics` |
| `app` | 컨텍스트 함수, RLS 헬퍼, 규칙 검사 함수 | | |

## 2. 핵심 관계

```mermaid
erDiagram
  TENANT ||--o{ MEMBERSHIP : has
  TENANT ||--o{ LEAD_SOURCE : has
  LEAD_SOURCE ||--o{ CAMPAIGN : has
  ACCOUNT ||--o{ CONTACT : has
  CONTACT ||--o{ LEAD : makes
  CAMPAIGN ||--o{ LEAD : brings
  MEMBERSHIP ||--o{ LEAD : "assigned"
  LEAD ||--o{ CALL : has
  CALL ||--o| TRANSCRIPT : "current"
  CALL ||--o| CALL_ANALYSIS : "current"
  CALL ||--o{ OBSERVATION : has
  CONCEPT ||--o{ OBSERVATION : labels
  LEAD ||--o{ FOLLOW_UP : has
  LEAD ||--o{ BRIEF : has
  LEAD ||--o{ JUDGMENT : has
  CONCEPT ||--o{ CONCEPT_RELATION : from
  PLAYBOOK ||--o{ PLAYBOOK_VERSION : has
  PROPOSAL ||--o| PLAYBOOK_VERSION : creates
  PROPOSAL ||--o{ LESSON : creates
  PROPOSAL ||--o| EXPERIMENT : tested_by
```

## 3. 모든 고객사 테이블이 지키는 규칙

`core`, `ai`, `kb`에 테이블을 추가할 때 아래 네 가지를 지킨다. 지키지 않으면 `app.check_tenant_invariants()`가 문제를 돌려주고 CI가 실패한다.

1. `tenant_id uuid not null references platform.tenant (id)` 컬럼을 둔다.
2. `unique (tenant_id, id)`를 둔다(분할 테이블은 기본키에 `tenant_id`를 포함한다).
3. 다른 고객사 테이블을 가리키는 외래키는 `(tenant_id, 대상 id)` 복합키로 건다.
4. `app.rls(...)` 또는 그 래퍼로 RLS를 켜고 강제한다. 권한은 이 절차가 `app_rw`에 준다. 직접 `grant`하지 않는다.

RLS 헬퍼는 읽기 조건과 쓰기 조건을 따로 받는다. 같은 고객사라는 조건은 항상 붙는다.

```sql
-- 전원이 읽고 리더 이상만 쓴다
call app.rls_tenant_write_guard('kb.concept', 'app.can_curate()');

-- 영업사원은 승인된 것만 읽고, 쓰기는 리더 이상만
call app.rls('kb.lesson',
  '(select app.can_curate()) or status in (''approved'', ''validated'')',
  '(select app.can_curate())');

-- 보이는 문의에 딸린 것만 읽는다({t}는 대상 테이블 이름으로 바뀐다)
call app.rls('core.call',
  '(select app.sees_all_content()) or exists (select 1 from core.lead l where l.tenant_id = {t}.tenant_id and l.id = {t}.lead_id)',
  '...');
```

식별자는 시간순 UUID(v7)를 쓴다. 최근 데이터가 색인의 한쪽에 모여 대량 적재 테이블의 쓰기 비용이 낮다.

## 4. 열람 범위

| 테이블 | 영업사원이 읽는 범위 | 쓰기 |
|---|---|---|
| `core.lead` | 본인에게 배정된 문의 | 본인 문의의 수정. 담당자 변경은 리더 이상과 시스템 |
| `core.contact`, `core.account` | 보이는 문의에 연결된 것 | 연락처는 보이는 것만, 거래처는 리더 이상 |
| `core.call`, `core.follow_up`, `core.recording_upload` | 보이는 문의에 딸린 것 | 같음 |
| `core.transcript` | 보이는 문의에 딸린 것 | 시스템만 |
| `ai.call_analysis`, `ai.brief` | 보이는 문의에 딸린 것. 그림자 분석(`mode = 'shadow'`)은 보지 못한다 | 시스템, 그리고 보이는 것에 대한 수정(요약 고치기, 브리프 평가) |
| `ai.judgment`, `ai.observation` | 보이는 문의에 딸린 것 | 시스템. 사람은 `decided_by = 'human'`인 행만 넣을 수 있다. |
| `ai.customer_card` | 보이는 문의가 하나라도 있는 연락처의 카드(이전 문의의 요약 포함, [ADR 0008](../adr/0008-judge-pass-and-customer-card.md)) | 시스템만. 사람의 수정은 `ai.correction`으로 |
| `ai.correction` | 보이는 문의에 딸린 것 | 본인 이름으로, 보이는 문의와 그 연락처에 대해서만 |
| `ai.judge_pass`, `ai.concept_mention`, `kb.relation_stat` | 볼 수 없음(통계는 리더 이상이 `analytics.concept_stats`로) | 시스템만 |
| `core.rep_daily_stats` | 본인 것 | 시스템만 |
| `kb.concept`, `kb.playbook` | 전부 | 리더 이상 |
| `kb.playbook_version` | 활성 버전 | 리더 이상 |
| `kb.lesson` | 승인된 것 | 리더 이상 |
| `kb.proposal`, `kb.experiment` | 볼 수 없음 | 리더 이상 |
| `ai.run`, `ai.gold_label`, `ai.calibration` | 볼 수 없음 | 시스템, 리더 이상 |
| `ai.stage_run`, `ai.decision`, `ai.prompt_block`, `ai.model_batch` | 볼 수 없음(리더 이상이 원가와 결정을 확인) | 시스템만 |
| `core.audit_log` | 볼 수 없음 | 추가만 가능. 수정과 삭제 권한 자체가 없다. |

영업사원이 직접 문의를 만드는 기능(수동 등록)은 API가 권한을 확인한 뒤 시스템 역할로 실행한다. 연락처와 문의를 한꺼번에 만들어야 해서 영업사원 역할의 쓰기 조건으로는 표현하지 않았다.

## 5. 범용성

고객이 개인이든 기업이든, 무엇을 팔든 같은 스키마를 쓴다.

- **개인과 기업.** 사람은 항상 `core.contact`다. 기업 고객이면 `core.account`에 묶는다. 개인 고객은 거래처 없이 연락처만 가진다.
- **업종별 항목.** 고객사가 `core.custom_field_def`에 항목을 정의하고 값은 `lead.attributes`, `contact.attributes`의 jsonb에 담는다. 항목마다 개인정보 여부(`is_pii`)와 AI 입력으로 쓸지(`use_in_ai`)를 정한다.
- **광고 양식.** 양식의 질문과 답은 `lead.form_answers`에 원문 그대로 둔다. 양식이 바뀌어도 스키마는 바뀌지 않는다.
- **업종별 지식.** 거절 사유, 구매 신호, 응대 방식은 열거형이 아니라 `kb.concept`의 행이다. 업종 기본 지식에서 복사해 시작하고 고객사가 고친다. 복사는 고객사를 열 때 시스템 컨텍스트에서 `app.apply_industry_pack()` 한 번이다: 고객사에 걸린 업종 팩의 최신 `active` 버전에서 개념(켜진 채, `origin = 'pack'`), 항목(같은 키가 없을 때), 플레이북(같은 이름이 없을 때, 리더 승인을 기다리는 `draft`), 재통화 정책(기본 정책이 없을 때)을 넣는다. 다시 불러도 이미 있는 것은 건드리지 않는다. 업종 팩의 원본은 레포의 `prompts/packs/`다.
- **진행 상태.** 문의의 상태는 모든 업종에 공통인 일곱 가지로 고정했다. 업종별 세부 단계가 필요해지면 사용자 정의 항목으로 둔다. 상태를 고객사마다 다르게 두면 분석 뷰와 판단 질문이 고객사마다 달라지기 때문이다.

## 6. 음성과 전사

요구사항 R2, R3에 해당한다.

| 단계 | 저장 위치 | 보관 |
|---|---|---|
| 녹음 파일 | 임시 저장소의 `<고객사>/` 접두사 | 전사 성공 직후 삭제. 실패해도 `delete_after`(업로드 후 24시간)가 지나면 삭제. 저장소의 수명 주기 규칙을 이중 안전장치로 둔다. |
| 가리기 전의 전사 | 워커의 메모리 | 저장하지 않는다. |
| 가린 뒤의 전사 | `core.transcript.body_enc` | 고객사 전용 키로 암호화. 보존 기간은 고객사 설정 |

`core.recording_upload`는 파일이 지워진 뒤에도 남는다. 언제 올라왔고 언제 지웠으며 삭제를 확인했는지(`deleted_at`, `delete_verified_at`)가 기록되어 "음성을 보관하지 않는다"는 약속의 증빙이 된다. 삭제되지 않은 행의 수는 운영 지표이고 0이어야 한다.

전사 본문은 구간 배열을 압축해 암호화한 문서 하나다.

```json
[
  {"seq": 0, "speaker": "rep",      "start_ms": 0,    "end_ms": 4200, "text": "안녕하세요, 문의 주셔서 연락드렸습니다.", "confidence": 0.94},
  {"seq": 1, "speaker": "customer", "start_ms": 4300, "end_ms": 7900, "text": "네, 가격이 궁금해서요.",               "confidence": 0.91}
]
```

AI가 만든 값의 근거는 인용문을 복사하지 않고 구간 번호 범위(`{"from_seq": 12, "to_seq": 14}`)로 가리킨다. 본문은 한 곳에만 있고, 전사본을 지우면 근거 문장도 함께 사라진다. 본문 없이 쓸 수 있는 수치(발화 비율, 질문 수 등)는 `transcript.metrics`에 평문으로 둔다.

## 7. 암호화

| 대상 | 방식 | 이유 |
|---|---|---|
| `contact.name_enc`, `phone_enc`, `email_enc` | 고객사 전용 데이터 키로 애플리케이션에서 암호화(AES-256-GCM) | DB나 백업이 유출되어도 읽을 수 없게 한다. |
| `contact.phone_bidx` | 정규화한 번호의 HMAC-SHA256(고객사 전용 키) | 암호화된 번호를 풀지 않고 같은 번호를 찾는다. 고객사마다 키가 달라 고객사 사이에서는 같은 번호도 다른 값이 된다. |
| `transcript.body_enc` | 압축 후 고객사 전용 데이터 키로 암호화 | 가장 민감한 본문 |
| 요약, 추출한 사실, 브리프 | 평문 | 검색과 분석에 쓰인다. 가린 뒤의 글에서 만들며 이름과 번호를 담지 않도록 출력 점검을 한다. |
| 광고 매체 토큰 등 비밀 | DB에 두지 않고 비밀 저장소에 두며 참조만 저장 | |

데이터 키는 KMS의 고객사별 키로 감싸 보관한다(봉투 암호화). 고객사가 해지하면 키를 폐기한다.

## 8. 상태 전이

### 8.1 문의 (`core.lead.status`)

```mermaid
stateDiagram-v2
  [*] --> new
  new --> assigned: 배정
  assigned --> in_progress: 첫 대화 성립
  in_progress --> won: 구매
  in_progress --> lost: 포기 또는 최대 차수 도달 후 종결
  assigned --> lost: 연결 불가로 종결
  new --> invalid: 잘못된 번호, 중복
  assigned --> invalid
  in_progress --> do_not_contact: 연락 거부
  assigned --> do_not_contact
  lost --> in_progress: 리더가 재개
```

- `won`, `lost`는 종결 시각이 있어야 한다(CHECK).
- 연락 거부는 문의와 연락처(`contact.do_not_call`) 양쪽에 남긴다. 같은 사람이 다른 광고로 다시 문의하면 새 문의가 생기지만, 연락처의 표시는 영업사원에게 보인다. 새 문의로 연락 거부가 풀리는지는 고객사 설정으로 둔다.

### 8.2 통화의 차수

- 통화 시도는 모두 `core.call`의 한 줄이다.
- 대화가 성립했는지는 판단 J2(`conversation_class = 'conversation'`)로 정한다. 통화 시간만으로 정하지 않는다. 짧아도 대화일 수 있고 길어도 음성 사서함일 수 있다.
- 대화가 성립한 통화에만 `round_no`를 순서대로 붙이고 `lead.round_count`를 올린다. 한 문의 안에서 차수는 유일하다(부분 유일 색인).
- 붙이는 곳은 `core.label_call` 하나다(시스템만, 통화 행을 잠그고). 같은 통화를 다시 분류해도 차수는 한 번만 붙고, 사람이 정한 결과(`outcome_source = 'human'`)는 덮지 않는다. AI 분류의 출처는 `jev`, `llm`, `rule`만 받는다.
- 최대 차수는 `follow_up_policy.max_rounds`(기본 3)이고, 리더가 문의 하나만 연장하면 `lead.max_rounds_override`에 적는다.

### 8.3 재통화 (`core.follow_up.status`)

`recommended`(AI 권장) → `scheduled`(영업사원 확정) → `done` 또는 `skipped`. 권장을 받지 않고 종결하면 `cancelled`, 확정 없이 권장 구간이 지나면 `expired`다. `scheduled`는 확정 시각과 확정자가 있어야 한다(CHECK).

### 8.4 개선안 (`kb.proposal.status`)

`proposed` → `approved` 또는 `rejected` → `applied` → (필요 시) `rolled_back`. 검토 없이 일정 기간이 지나면 `expired`다. `approved`, `applied`, `rolled_back`은 검토자와 검토 시각이 있어야 한다(CHECK).

## 9. AI 기록의 구조

| 테이블 | 한 줄의 의미 | 특징 |
|---|---|---|
| `ai.run` | 모델 호출 한 번 | 비용, 지연, 실제 응답한 모델 버전. 본문은 저장하지 않는다. 월별 분할 |
| `ai.call_analysis` | 통화 한 건의 요약과 추출한 사실 | 사실마다 근거 구간을 가진다. 영업사원이 고치면 `edited_by`가 남는다. 그림자 프롬프트의 결과는 `mode = 'shadow'`로 남고 현재 판이 되지 않는다. 코드가 버린 항목 수는 `drop_counts.code` |
| `ai.judge_pass` | Jev 요청 한 건의 답 전체(통화당, 질문 묶음당 한 행) | 질문 묶음(`platform.question_set`)과 모델 버전. 통화 대상의 Jev 판단은 여기에만 있다. Jev가 실패해 대체 과제가 답했으면 `source = 'llm'`. 그림자 묶음은 `mode = 'shadow'` |
| `ai.judgment` | 상위 단계로 넘긴 항목, 사람의 판단, 통화가 아닌 대상 | 누가 정했는지(`llm`, `human`, `rule`), 확신도, 쓴 기준값, 넘긴 이유, 1차 결과 |
| `ai.customer_card` | 연락처 한 명의 카드 | 양식, 통화 추출, 사람 수정을 병합해 원천에서 매번 다시 계산. 같은 원천이면 같은 카드(해시). 통화를 읽을 때는 저장된 판이 아니라 그 통화 시작 전의 원천으로 계산한 카드를 쓴다(`ai.build_customer_card(연락처, 기준 시각)`) |
| `ai.concept_mention` | 개념 목록에 없는 표현 | 개념 후보 제안의 재료 |
| `ai.observation` | 통화에 개념이 나타났다는 기록 | 라벨링의 결과. 지식 통계의 재료 |
| `ai.brief` | 통화 전 참고 자료 | 쓴 근거와 플레이북 버전, 출력 점검 결과, 영업사원의 평가 |
| `ai.correction` | 사람이 AI 결과를 고친 기록 | 이전 값과 이후 값 |
| `ai.gold_label` | 정답 라벨 | 보정용과 시험용으로 처음부터 나눈다. |
| `ai.calibration` | 질문과 모델 버전별 기준값 | 표본 수와 그 기준에서의 정확도를 함께 둔다. |
| `ai.stage_run` | 통화 한 건의 단계 실행 한 번 | (통화, 단계, 단계 버전, 입력 해시)의 첫 성공이 정본. 결과 행의 id만 가리킨다 |
| `ai.decision` | 코드가 내린 결정 한 건(대조, 재통화 시점, 포인트 계획) | 정책 버전, 입력 id, 난수, 출력. 같은 입력이면 한 행 |
| `ai.next_point` | 다음 통화에서 짚을 포인트 | 걸림돌(`obstacle`), 포인트 0~3개(연결한 화법 `track`), 피할 것(`avoid`), 화법을 찾은 플레이북 버전, 차수, 차선(실시간·배치), 근거 구간. 넣을 때 트리거가 근거 없는 줄을 버리고 화법 키를 그 버전의 항목으로 바꾸며 버린 수를 센다. 그림자는 `mode = 'shadow'` |
| `ai.model_batch` | 모델 배치 제출 한 건 | 사업자 배치 id와 항목의 id만. 요청 본문은 두지 않는다(같은 입력으로 다시 만들 수 있다) |

다시 실행해 새 결과가 생기면 이전 행을 지우지 않고 `is_current = false`로 둔다. 현재 값은 부분 유일 색인으로 하나만 있다. 어떤 브리프가 어떤 판단을 보고 만들어졌는지 나중에 되짚을 수 있다.

`ai.run`은 분할 테이블이라 다른 테이블에서 외래키로 가리키지 않는다. `run_id`는 값만 저장한다.

**정의 테이블은 고치지 않는다.** `platform.prompt_version`, `platform.question_def`, `platform.question_set`, `platform.industry_pack`의 행은 상태만 바뀐다(트리거). 프롬프트 버전의 내용 해시는 DB가 계산한다. 판단 묶음의 구성원은 묶음이 `draft`일 때만 넣고 뺀다. 단계 기록의 입력 해시가 버전 id와 내용 해시를 담으므로, 같은 id의 내용이 바뀌면 지난 결과가 새 내용의 결과처럼 읽히기 때문이다. 정의는 레포의 `prompts/` 파일을 등록기가 새 버전으로 넣는다([ADR-0009](../adr/0009-prompt-registry-files.md)).

## 10. 초기 데이터 반입

운영 파트너에게서 받는 기존 영업 데이터는 구조를 모르는 상태로 온다. 여러 고객사의 데이터가 한 덩어리로 섞여 있을 수 있고, 고객사별로 나누고 표시하는 일은 라프가 한다. 그래서 받은 데이터를 바로 업무 테이블에 넣지 않고 `intake` 구역을 거친다.

```mermaid
flowchart LR
  A[원본 수령] --> B[intake.raw_row에 그대로 적재]
  B --> C[항목과 값의 분포 파악]
  C --> D[고객사 분류 규칙 작성<br/>intake.label_rule]
  D --> E[미분류 행이 0이 될 때까지 반복]
  E --> F[항목 대응표 작성<br/>intake.field_mapping]
  F --> G[고객사 하나씩 core에 적재<br/>그 고객사의 컨텍스트에서]
  G --> H[건수와 표본 대조]
  H --> I[원본 행 삭제, 시각 기록]
```

- 분류는 규칙으로 한다("이 열의 값이 이러하면 이 고객사"). 규칙마다 맞은 행 수를 남겨 나중에 설명할 수 있게 한다. 규칙으로 나뉘지 않는 행은 사람이 본다.
- **한 행은 한 고객사에만 속한다.** 분류가 끝나지 않은 행은 적재하지 않는다.
- 적재는 고객사마다 따로, 그 고객사의 컨텍스트를 건 트랜잭션에서 한다. 적재 코드도 RLS를 받으므로 분류가 잘못되지 않는 한 다른 고객사에 들어갈 수 없다.
- 과거 통화의 녹음이나 메모가 있으면 같은 통화 처리 흐름을 야간 등급으로 태운다. 이 결과가 판단 기준값 보정과 초기 영업 지식의 재료가 된다.
- 적재와 대조가 끝나면 원본 행을 지운다. `intake`는 `app_rw`와 `app_analytics`에 닫혀 있다.

## 11. 보존과 삭제

| 대상 | 기본값(고객사가 바꿀 수 있음) |
|---|---|
| 녹음 파일 | 전사 직후 삭제, 늦어도 24시간 |
| 전사 본문 | 결정 필요([06-open-decisions.md](06-open-decisions.md)) |
| 요약, 판단, 관찰 | 문의와 같은 기간 |
| 감사 기록, 모델 호출 기록 | 월별 분할 조각 단위로 보관 후 삭제 |
| 반입 원본 | 적재 확인 직후 삭제 |

- 고객 한 사람의 삭제 요청이 오면 연락처를 기준으로 문의, 통화, 전사, AI 결과를 지운다. 모든 하위 행이 `(tenant_id, lead_id)`로 이어져 있어 빠짐없이 따라갈 수 있다. 집계 수치는 남는다.
- 고객사 해지는 고객사의 행 전체를 지우고 데이터 키를 폐기한다.

## 12. 분석 뷰

관리자 분석과 AI 질의는 `analytics`의 뷰만 읽는다.

| 뷰 | 내용 |
|---|---|
| `analytics.lead_facts` | 문의 한 건당 한 줄. 유입 경로, 광고, 상품, 담당자, 첫 통화까지의 시간, 차수, 결과와 사유 |
| `analytics.call_facts` | 통화 한 건당 한 줄. 담당자, 시각, 통화 시간, 대화 성립 여부, 차수, 결과, 요약 |
| `analytics.call_concepts` | 통화와 개념의 쌍. 어떤 거절 사유와 신호가 나왔는지 |
| `analytics.follow_up_facts` | 재통화 권장과 확정, 권장을 따랐는지, 완료 여부 |
| `analytics.rep_daily` | 영업사원별 일일 성과 |
| `analytics.card_facts` | 고객 카드의 사실 한 개당 한 줄. 키, 범위, 출처, 충돌, 오래됨 |
| `analytics.concept_stats` | 가장 최근 스냅숏의 개념·관계 통계. 문의 수, 유효 문의 수(가중), 축소한 비율 |

뷰에는 이름, 전화번호, 전사 본문이 없다. 뷰의 열 이름과 의미는 관리자 질의의 의미 사전이 된다([03-ai-layer.md](03-ai-layer.md) 8장).

## 13. 검증

```bash
PG_BIN=/usr/lib/postgresql/16/bin db/tests/run.sh             # 스키마 적용 + 격리 테스트
PG_BIN=/usr/lib/postgresql/16/bin db/tests/mutation_check.sh  # 테스트가 실제로 잡아내는지 확인
```

`db/tests/010_isolation.sql`이 확인하는 것:

1. 스키마 규칙 검사 통과
2. 컨텍스트가 없으면 모든 테이블에서 0행
3. 한 고객사의 리더 컨텍스트에서 모든 테이블을 돌며 다른 고객사의 행이 0건
4. 다른 고객사 이름으로 쓰기, 고객사 바꾸기, 반입 구역과 계정 목록 읽기, 감사 기록 수정, 워커가 아닌 역할의 전사 쓰기가 모두 거부됨
5. RLS를 받지 않는 역할로도 다른 고객사의 행을 가리키는 데이터를 넣을 수 없음(복합 외래키)
6. 영업사원은 본인 담당 문의와 그에 딸린 기록만 보고, 담당자를 바꾸거나 지식을 승인 상태로 넣거나 AI 판단인 것처럼 넣을 수 없음
7. 설정 전용 운영자는 설정만 보고 고객 대화는 보지 못함
8. 분석 역할은 뷰만 읽고, 뷰에서도 현재 고객사만 나오며, 컨텍스트를 바꿀 수 없음
9. 사람의 확인이 필요한 상태(개선안 승인, 재통화 확정, 플레이북 활성화)는 확인자 없이 될 수 없음
