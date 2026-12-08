// 과제마다 모델에 보내는 출력 스키마. 코드의 계약(contracts)에서 만들고 프롬프트 버전에 함께 저장한다.
// 계약이 바뀌면 스키마가 바뀌고, 등록기는 같은 글이라도 새 버전을 만든다(내용 해시에 스키마가 들어간다).
// 여기 없는 과제는 프롬프트 파일로 등록할 수 없다.
import { ComprehendOutput, JudgeFallbackOutput, PointsOutput, toApiSchema } from '@sales-ai/contracts';

export const TASK_OUTPUTS: Readonly<Record<string, Record<string, unknown>>> = {
  'call.comprehend': toApiSchema(ComprehendOutput),
  'call.scan_fallback': toApiSchema(JudgeFallbackOutput),
  'call.gate_b_fallback': toApiSchema(JudgeFallbackOutput),
  'call.points': toApiSchema(PointsOutput),
};
