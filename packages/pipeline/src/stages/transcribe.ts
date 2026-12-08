// 전사 + 가림 + 저장. 가리기 전 글은 이 단계의 run() 안 메모리에만 있다: 전사 API의 응답을 받자마자 가리고,
// 돌려주고 저장하는 것은 가린 발화뿐이다(본문은 압축 후 고객사 키로 암호화). 음성은 저장이 끝난 뒤 processCall이 지운다.
// 가림이 실패하면 아무것도 저장하지 않고 다음 단계로 넘기지 않는다(예외 → 작업 재시도).
import { gunzipSync, gzipSync } from 'node:zlib';
import type { Segment } from '@sales-ai/contracts';
import { redactSegments, REDACTION_VERSION, toLines, transcriptMetrics, type KnownPii } from '@sales-ai/domain';
import { ZERO_USAGE } from '@sales-ai/ai';
import type { FieldCipher, Tx } from '@sales-ai/db';
import type { AudioStore, Transcriber } from '../ports.ts';
import type { CallInfo, UploadInfo } from '../read.ts';
import { okOutcome, type Stage } from '../stage.ts';

export interface TranscribeInput {
  readonly call: CallInfo;
  readonly upload: UploadInfo;
  readonly known: KnownPii; // 해시 재료에 넣지 않는다(개인정보)
}

export interface BodySegment {
  readonly seq: number;
  readonly speaker: 'R' | 'C';
  readonly text: string; // 가린 글
  readonly start_ms: number;
  readonly end_ms: number;
  readonly confidence: number | null;
}

export interface TranscriptData {
  readonly segments: Segment[]; // 가린 발화(모델 입력과 근거 번호의 기준)
  readonly body: readonly BodySegment[]; // 저장 형태(시각과 신뢰도 포함)
  readonly counts: Readonly<Record<string, number>>; // 가린 항목의 종류별 개수
  readonly provider: string;
  readonly model: string;
  readonly durationMs: number;
}

// 다음 단계가 받는 것: 저장된 전사본(가린 글).
export interface StoredTranscript extends TranscriptData {
  readonly id: string;
}

// 토큰 수 어림(한국어 약 1.5자/토큰). 단계별 토큰 예산을 보는 용도이고 과금에는 쓰지 않는다.
const estimateTokens = (s: string) => Math.ceil(s.length / 1.5);

export function transcribeStage(deps: { transcriber: Transcriber; audio: AudioStore; cipher: FieldCipher }): Stage<TranscribeInput, TranscriptData, StoredTranscript> {
  return {
    name: 'transcribe',
    version: 1,
    hashInput: ({ upload }) => ({ upload: upload.id, sha256: upload.sha256, redaction: REDACTION_VERSION }),
    async run({ upload, known }) {
      const audio = await deps.audio.fetch(upload.objectKey);
      const t = await deps.transcriber.transcribe(audio, { language: 'ko' });
      const red = redactSegments(
        t.segments.map((s) => ({ seq: s.seq, speaker: s.speaker, text: s.text })),
        known,
      );
      const timing = new Map(t.segments.map((s) => [s.seq, s]));
      const body = red.segments.map((s) => {
        const raw = timing.get(s.seq);
        return { seq: s.seq, speaker: s.speaker, text: s.text, start_ms: raw?.startMs ?? 0, end_ms: raw?.endMs ?? 0, confidence: raw?.confidence ?? null };
      });
      const data: TranscriptData = { segments: red.segments, body, counts: red.counts, provider: t.provider, model: t.model, durationMs: t.durationMs };
      return okOutcome(data, [
        {
          taskKey: 'call.transcribe',
          provider: `stt:${t.provider}`,
          model: t.model,
          promptVersionId: null,
          lane: null,
          status: 'ok',
          errorCode: null,
          effort: null,
          stopReason: null,
          refusalCategory: null,
          usage: ZERO_USAGE,
          audioSeconds: Math.ceil(t.durationMs / 1000),
          costUsd: t.costUsd,
          latencyMs: t.latencyMs,
          batch: false,
          requestHash: null,
        },
      ]);
    },
    async persist(tx, { call, upload }, out, meta) {
      const sealed = deps.cipher.seal(call.tenantId, 'transcript.body', gzipSync(Buffer.from(JSON.stringify(out.body), 'utf8')));
      await tx.query('update core.transcript set is_current = false where call_id = $1 and is_current', [meta.callId]);
      const r = await tx.query<{ id: string }>(
        `insert into core.transcript (tenant_id, call_id, lead_id, version, stt_provider, stt_model, duration_ms, segment_count,
                                      token_estimate, body_enc, metrics, redaction_version, redaction_summary, run_id)
         values (app.tenant_id(), $1, $2,
                 coalesce((select max(version) from core.transcript where call_id = $1), 0) + 1,
                 $3, $4, $5, $6, $7, $8, $9, $10, $11, $12)
         returning id`,
        [
          meta.callId,
          call.leadId,
          out.provider,
          out.model,
          out.durationMs,
          out.segments.length,
          estimateTokens(toLines(out.segments)),
          sealed,
          JSON.stringify(transcriptMetrics(out.segments)),
          REDACTION_VERSION,
          JSON.stringify(out.counts),
          meta.runIds[0] ?? null,
        ],
      );
      await tx.query(`update core.recording_upload set status = 'transcribed' where id = $1 and status = 'uploaded'`, [upload.id]);
      await tx.query(`update core.call set capture_status = 'transcribed' where id = $1`, [meta.callId]);
      return r.rows[0]!.id;
    },
    load: (tx, ref) => loadTranscript(tx, deps.cipher, ref),
  };
}

export async function loadTranscript(tx: Tx, cipher: FieldCipher, transcriptId: string | null): Promise<StoredTranscript> {
  const r = await tx.query<{
    tenant_id: string;
    body_enc: Buffer | null;
    redaction_summary: Record<string, number>;
    stt_provider: string;
    stt_model: string;
    duration_ms: number | null;
  }>('select tenant_id, body_enc, redaction_summary, stt_provider, stt_model, duration_ms from core.transcript where id = $1', [transcriptId]);
  const x = r.rows[0];
  if (!x?.body_enc || transcriptId === null) throw new Error('전사본 본문이 없음(보존 기간이 지나 지웠거나 없는 id)');
  const body = JSON.parse(gunzipSync(cipher.open(x.tenant_id, 'transcript.body', x.body_enc)).toString('utf8')) as BodySegment[];
  return {
    id: transcriptId,
    segments: body.map((s) => ({ seq: s.seq, speaker: s.speaker, text: s.text })),
    body,
    counts: x.redaction_summary,
    provider: x.stt_provider,
    model: x.stt_model,
    durationMs: x.duration_ms ?? 0,
  };
}
