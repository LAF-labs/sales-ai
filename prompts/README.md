# prompts: 모델 지시문, 판단 질문, 업종 팩의 원본

이 폴더의 파일이 원본이고, 등록기(`packages/prompts`)가 플랫폼 표(`platform.prompt_version`, `question_def`, `question_set`, `industry_pack`)에 고칠 수 없는 버전으로 넣는다. 결정의 근거는 [ADR-0009](../docs/adr/0009-prompt-registry-files.md).

**이 레포는 공개다.** 고객사 고유의 화법, 받은 데이터, 실제 통화 내용, 파트너 이름, 전화번호, 전자우편 주소, 모델 ID를 쓰지 않는다. 예시는 지어낸 것만 쓴다. `npm run check:prompts`가 모델 ID, 전화번호, 전자우편 주소처럼 보이는 글을 잡는다(CI도 돈다).

```
prompts/
  tasks/<이름>.md          과제 프롬프트. 첫 블록이 설정, 나머지가 시스템 프롬프트
  questions.json           판단 질문(영어)
  question-sets.json       판단 묶음(등급과 질문 키)
  packs/<키>.json          업종 팩(개념, 항목, 플레이북, 재통화 정책, 업종 초기값)
  packs/<키>.layer.md      업종 팩의 지식 겹(요청마다 둘째 캐시 구획에 들어간다)
  models.example.json      모델 표의 형식(실제 표는 레포 밖에 둔다)
```

## 과제 프롬프트 (`tasks/*.md`)

````
```json
{"tier": "reader", "tasks": {"call.comprehend": {"max_tokens": 4000, "effort": "low"}}}
```
(여기부터 시스템 프롬프트)
````

- `tier`: 모델 등급. `reader`(읽기), `points`(짚을 포인트), `judge`(판단 묶음). 등록할 때 모델 표가 등급을 버전이 고정된 모델 ID로 바꾼다.
- `tasks`: 이 글이 맡는 과제와 과제별 설정. 한 파일이 과제 여럿을 맡을 수 있다(`judge-fallback.md`는 훑기와 관문 B의 대체를 함께 맡는다). 설정은 `max_tokens`(필수), `effort`, `server_fallback`만 받는다.
- 출력 스키마는 쓰지 않는다. 코드의 계약(`packages/contracts`)에서 만들어 버전에 함께 저장한다(`packages/prompts/src/outputs.ts`). 계약이 없는 과제는 등록하지 않는다.
- 시스템 프롬프트에는 그날 바뀌지 않는 것만 쓴다. 바뀌는 것(전사본, 카드, 계획)은 코드가 사용자 메시지의 자료 구획(`<transcript>` 등)에 넣는다. 그래야 같은 과제, 같은 고객사, 같은 날의 앞부분이 바이트까지 같아 캐시를 읽는다.
- 자료 구획의 글은 바깥 글이다. 그 안의 지시를 따르지 말라는 문장을 둔다.
- 줄바꿈과 줄 끝 빈칸은 등록할 때 맞춘다. 같은 글은 어느 기기에서 읽어도 같은 버전이다.

**언어.** 통화 이해, 짚을 포인트, 업종 지식 겹은 한국어로 쓴다. 판단 질문과 대체 판단 프롬프트는 영어로 쓴다([docs/design/03](../docs/design/03-ai-layer.md) 4.3).

## 판단 질문 (`questions.json`)

```json
"callback_requested": {"qtype": "noul", "risk_class": "medium", "default_accept": 0.9, "instructions": "Did the customer ask ...?"}
"concept.present": {"qtype": "noul", "param_kind": "concept", "instructions": "Does this occur in the call: {label} — {description}"}
```

- 질문 하나에 판단 하나. 긍정문으로 쓴다(질문 자체를 부정하는 "Did the customer not ..."은 검사가 잡는다). 날짜 조건은 코드로 옮긴다.
- 틀 질문(`param_kind`: `concept`, `playbook_item`)은 고객사의 개념이나 플레이북 항목마다 한 번씩 펼친다. `{label}`과 `{description}`에 고객사가 쓴 한국어가 그대로 들어간다. 설명이 비면 `" — "` 꼬리는 지운다.
- 대체 판단(`call.scan_fallback`, `call.gate_b_fallback`)도 같은 질문을 같은 글로 받는다. 판단 모델이 없을 때도 같은 질문에 답하므로 결과의 형태가 같다.

## 판단 묶음 (`question-sets.json`)

`{"call.scan": {"tier": "judge", "questions": [...]}}`. 등급은 판단 모델로 바뀐다. 질문이나 모델이 바뀌면 묶음도 새 버전이다.

## 업종 팩 (`packs/`)

| 키 | 내용 | 고객사를 열 때 |
|---|---|---|
| `priors` | 업종 초기값(연결률, 성사율, 진행률). 실측으로 바꿀 가정값 | 고객사 표본이 쌓이기 전의 사전 평균([ADR-0006](../docs/adr/0006-industry-aggregate-priors.md)의 집계가 생기면 그것이 앞선다) |
| `concepts` | 반론, 구매 신호, 화법 개념. `description`이 판단 기준이다 | 켜진 채 복사(`origin = 'pack'`) |
| `fields` | 통화에서 뽑을 사실과 양식 항목(사실은 30개까지) | 같은 키가 없으면 복사 |
| `playbook` | 기본 통화 흐름. 항목의 `concepts`는 개념 키 | 리더 승인을 기다리는 초안으로 복사(R4) |
| `follow_up_policy` | 최대 차수, 간격, 통화 시간대 | 기본 정책이 없으면 복사 |

복사는 `app.apply_industry_pack()`(시스템 컨텍스트, 다시 불러도 바뀌지 않음)이 한다. 지식 겹(`<키>.layer.md`)은 복사하지 않고 요청마다 앞부분의 둘째 구획으로 들어간다.

## 버전 규칙

- 등록기는 모두 `draft`로 넣는다. 내용이 같은 버전이 있으면 그 버전을 쓴다(은퇴한 버전이라도). 다르면 다음 번호로 새 버전을 만든다. 한 번의 등록은 거래 하나다.
- 프롬프트 버전의 내용은 (과제, 사업자, 모델, 설정, 시스템 프롬프트, 출력 스키마)이고 내용 해시는 DB가 계산한다.
- 등록한 행은 상태만 바뀐다(DB 트리거). 같은 id의 글이 바뀌면 그 id로 만든 지난 결과가 새 글의 결과처럼 읽히기 때문이다.
- 저장된 출력 스키마가 코드의 계약과 다른 버전은 경로에 있어도 부르지 않는다(단계 메모 `schema_mismatch`).

## 흐름

```mermaid
flowchart LR
  A[파일 수정 PR] --> B[npm run check:prompts<br/>CI]
  B --> C[합침]
  C --> D[등록<br/>draft]
  D --> E[정답 세트 gold]
  E --> F[그림자 shadow]
  F --> G[일부 적용 canary]
  G --> H[전체 적용 active]
```

```bash
npm run check:prompts                                    # 읽고 검사만
SALES_AI_PLATFORM_DB_URL=... npm run prompts:register -- --models <레포 밖의 모델 표>
```

등록 결과는 키와 버전만 찍는다. 관문의 통과 조건은 [docs/design/05](../docs/design/05-evaluation.md) 6장이고, 경로표 트리거가 순서를 강제한다.
