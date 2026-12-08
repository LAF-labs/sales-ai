// 판단 모델(Jev)의 계약: 질문 목록 → 질문별 확률. 얼리 액세스라 실제 요청 형식은 계약 전에 확인한다(docs/design/08 10장).
// 같은 계약을 생성형 모델(Haiku)로 구현한 대체 과제(call.*_fallback)는 파이프라인이 경로표로 부른다.
import { ZERO_USAGE, type ModelFailure, type Usage } from './types.ts';

export interface JudgeQuestion {
  readonly key: string; // platform.question_def.key
  readonly version: number;
  readonly param: string; // 틀 질문이면 항목(개념) key, 아니면 ''
  readonly text: string; // 지시문. 틀 질문이면 {label}, {description}을 채운 것
}

export interface JudgeRequest {
  readonly taskKey: string;
  readonly model: string; // platform.question_set.model(버전이 고정된 ID)
  readonly questions: readonly JudgeQuestion[];
  readonly transcript: string; // 가린 전사본의 한 줄 형식. 바깥 글이므로 질문과 다른 칸으로 보낸다
}

export interface JudgeAnswer {
  readonly key: string;
  readonly param: string;
  readonly p: number;
}

export type JudgeResult =
  | {
      readonly ok: true;
      readonly answers: readonly JudgeAnswer[];
      readonly model: string;
      readonly usage: Usage;
      readonly latencyMs: number;
    }
  | {
      readonly ok: false;
      readonly failure: ModelFailure;
      readonly code: string;
      readonly retryable: boolean;
      readonly model: string | null;
      readonly usage: Usage;
      readonly latencyMs: number;
    };

export interface JudgeClient {
  judge(req: JudgeRequest): Promise<JudgeResult>;
}

// 계약 전 자리. 파이프라인은 이 실패를 받으면 대체 과제로 간다.
export class NotConfiguredJudge implements JudgeClient {
  async judge(): Promise<JudgeResult> {
    return { ok: false, failure: 'not_configured', code: 'jev_not_configured', retryable: false, model: null, usage: ZERO_USAGE, latencyMs: 0 };
  }
}
