// 모델 호출의 계약. 프롬프트 본문과 모델 ID는 코드에 없다: 경로표(platform.prompt_route)와
// 프롬프트 버전(platform.prompt_version)에서 온다(CLAUDE.md).

export type Effort = 'low' | 'medium' | 'high' | 'xhigh' | 'max';

// 프롬프트 버전의 params 중 이 어댑터가 읽는 것. 표본 추출 값(temperature 등)은 읽지도 보내지도 않는다.
export interface RouteParams {
  readonly max_tokens: number; // 생각 토큰을 포함한 상한
  readonly effort?: Effort;
  readonly server_fallback?: boolean; // 실시간 호출에서 사업자 측 거절 대체를 켠다(지원 모델만)
}

export interface PromptRoute {
  readonly lane: 'active' | 'canary' | 'shadow';
  readonly isPrimary: boolean;
  readonly promptVersionId: string;
  readonly provider: string; // anthropic, jev, fake
  readonly model: string; // 버전이 고정된 모델 ID
  readonly params: RouteParams;
  readonly outputSchema: Record<string, unknown>;
  readonly contentHash: string;
  readonly systemPrompt: string;
}

// 앞부분 세 겹. 앞에서부터 바뀌는 빈도가 낮다: 공통 지시(프롬프트 버전) → 업종 팩 → 고객사 블록(하루 한 번).
export interface PromptLayers {
  readonly common: string;
  readonly pack: string;
  readonly tenant: string;
}

// 바깥에서 온 글(전사본, 카드, 양식 응답)은 지시문에 이어 붙이지 않고 자료 구획에 넣는다.
export interface DataSection {
  readonly tag: 'transcript' | 'card' | 'plan' | 'concepts' | 'questions' | 'tracks' | 'previous_points' | 'form';
  readonly body: string;
}

export interface ModelRequest {
  readonly taskKey: string;
  readonly route: PromptRoute;
  readonly layers: PromptLayers;
  readonly data: readonly DataSection[];
  readonly tail: string; // 맨 뒤에 두는 바뀌는 값(오늘 날짜, 통화 시각 등). 캐시 구획 밖
}

export interface Usage {
  readonly input: number; // 캐시 밖 입력
  readonly output: number; // 생각 토큰 포함
  readonly cacheRead: number;
  readonly cacheWrite5m: number;
  readonly cacheWrite1h: number;
}
export const ZERO_USAGE: Usage = { input: 0, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0 };

export type ModelFailure = 'refusal' | 'max_tokens' | 'invalid_output' | 'api_error' | 'not_configured';

export type ModelResult =
  | {
      readonly ok: true;
      readonly json: unknown;
      readonly model: string; // 응답이 알려 준 모델
      readonly usage: Usage;
      readonly stopReason: string;
      readonly latencyMs: number;
    }
  | {
      readonly ok: false;
      readonly failure: ModelFailure;
      readonly code: string; // 짧은 코드(본문 없음)
      readonly retryable: boolean;
      readonly model: string | null;
      readonly usage: Usage;
      readonly stopReason: string | null;
      readonly refusalCategory: string | null;
      readonly latencyMs: number;
    };

export interface ModelClient {
  complete(req: ModelRequest, opts: { readonly realtime: boolean }): Promise<ModelResult>;
}

// 배치(50% 할인, 사업자 측 대체 없음). 결과는 custom_id로 찾는다.
export interface BatchClient {
  submit(items: ReadonlyArray<{ customId: string; req: ModelRequest }>): Promise<string>;
  collect(batchId: string): Promise<{ done: false } | { done: true; results: ReadonlyMap<string, ModelResult> }>;
}
