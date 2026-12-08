// 입력 해시 = 정렬된 JSON(domain.canonicalJson)의 SHA-256.
import { createHash } from 'node:crypto';
import { canonicalJson } from '@sales-ai/domain';

export function inputHash(value: unknown): Buffer {
  return createHash('sha256').update(canonicalJson(value), 'utf8').digest();
}
export const hex = (b: Buffer) => b.toString('hex');
