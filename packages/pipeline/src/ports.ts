// 파이프라인이 바깥에 기대는 것. 구현은 배포 쪽이 넣고, 시험은 가짜를 넣는다.
import type { BatchClient, JudgeClient, ModelClient } from '@sales-ai/ai';
import type { Database, FieldCipher } from '@sales-ai/db';

// 전사 API가 돌려주는 발화. 화자는 어댑터가 R(영업사원), C(고객)로 맞춘다(통화 녹음은 두 채널이다).
export interface RawSegment {
  readonly seq: number;
  readonly speaker: 'R' | 'C';
  readonly text: string;
  readonly startMs: number;
  readonly endMs: number;
  readonly confidence: number | null;
}

export interface Transcription {
  readonly segments: readonly RawSegment[];
  readonly provider: string; // 전사 사업자
  readonly model: string; // 버전이 고정된 전사 모델
  readonly durationMs: number;
  readonly costUsd: number | null;
  readonly latencyMs: number;
}

// 가리기 전 글은 이 함수의 반환값으로만 메모리에 있고, 가림 단계를 지나면 버려진다(DB, 로그, 오류 보고에 남지 않는다).
export interface Transcriber {
  transcribe(audio: Buffer, opts: { readonly language: string }): Promise<Transcription>;
}

// 녹음 임시 저장소. 고객사별 접두사 아래에만 둔다. 전사본을 저장한 뒤 지운다.
// delete는 지운 것을 확인한 뒤에 끝난다(확인하지 못하면 던진다). 그때 삭제 기록을 남긴다.
export interface AudioStore {
  fetch(objectKey: string): Promise<Buffer>;
  delete(objectKey: string): Promise<void>;
}

export interface PipelineDeps {
  readonly db: Database; // app_rw. 단계는 그 고객사의 시스템 컨텍스트에서 돈다
  readonly models: ModelClient; // 공급자별 어댑터(ProviderRouter)
  readonly batches: Readonly<Record<string, BatchClient>>; // 공급자별 배치(없는 공급자의 일은 실시간으로 한다)
  readonly judge: JudgeClient; // 판단 모델(Jev). 계약 전에는 NotConfiguredJudge
  readonly transcriber: Transcriber;
  readonly audio: AudioStore;
  readonly cipher: FieldCipher;
  readonly clock: () => Date;
}
