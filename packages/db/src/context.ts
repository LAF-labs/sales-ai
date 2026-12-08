// 서명된 거래 단위 컨텍스트(app.ctx)를 만든다. 형식과 서명 방식은 db/schema/010_foundation.sql의 app.tenant_id()와 같다.
//   값    v1.<키 번호>.<고객사>.<구성원 또는 빈 값>.<역할>.<HMAC-SHA256 hex>
//   서명  HMAC(키, 'v1|<키 번호>|<고객사>|<구성원>|<역할>|<pid>|<거래 시작 시각, epoch 마이크로초>')
// 서명이 연결(pid)과 거래 시각에 묶이므로 값을 다른 연결이나 다음 거래에서 다시 쓸 수 없다.
// 근거: docs/adr/0007-signed-context-and-query-gate.md

import { createHmac } from 'node:crypto';

export const ROLES = ['rep', 'leader', 'admin', 'system', 'operator_config', 'operator_full'] as const;
export type Role = (typeof ROLES)[number];

export interface TenantContext {
  readonly tenantId: string;
  readonly membershipId: string | null;
  readonly role: Role;
}

export interface ContextKey {
  readonly id: number;
  readonly secret: Buffer;
}

// DB가 app.ctx_binding()으로 돌려주는 값. xactUs는 bigint라 문자열로 받는다.
export interface ContextBinding {
  readonly pid: number;
  readonly xactUs: string;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
// app.ctx_format()과 같은 정규식. SET LOCAL에 글자 그대로 넣기 전에 이것으로 확인한다.
export const CONTEXT_FORMAT =
  /^v1\.[0-9]{1,4}\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})?\.(rep|leader|admin|system|operator_config|operator_full)\.[0-9a-f]{64}$/;

export class ContextError extends Error {
  override readonly name = 'ContextError';
}

export function validateContext(ctx: TenantContext): TenantContext {
  const tenantId = ctx.tenantId.toLowerCase();
  const membershipId = ctx.membershipId === null ? null : ctx.membershipId.toLowerCase();
  if (!UUID.test(tenantId)) throw new ContextError('고객사 id 형식이 틀림');
  if (membershipId !== null && !UUID.test(membershipId)) throw new ContextError('구성원 id 형식이 틀림');
  if (!(ROLES as readonly string[]).includes(ctx.role)) throw new ContextError('알 수 없는 역할');
  // 사람의 역할(rep, leader, admin)은 구성원이 있어야 한다. 시스템과 운영자는 없어도 된다.
  if ((ctx.role === 'rep' || ctx.role === 'leader' || ctx.role === 'admin') && membershipId === null) {
    throw new ContextError('구성원 없이 사람의 역할을 쓸 수 없음');
  }
  return { tenantId, membershipId, role: ctx.role };
}

export function validateKey(key: ContextKey): void {
  if (!Number.isInteger(key.id) || key.id < 1 || key.id > 9999) throw new ContextError('키 번호는 1~9999');
  if (key.secret.length < 32) throw new ContextError('키는 32바이트 이상');
}

export function signContext(key: ContextKey, ctx: TenantContext, binding: ContextBinding): string {
  validateKey(key);
  const c = validateContext(ctx);
  if (!Number.isInteger(binding.pid) || !/^[0-9]{1,20}$/.test(binding.xactUs)) {
    throw new ContextError('연결 식별자 형식이 틀림');
  }
  const fields = ['v1', String(key.id), c.tenantId, c.membershipId ?? '', c.role];
  const mac = createHmac('sha256', key.secret)
    .update([...fields, String(binding.pid), binding.xactUs].join('|'), 'utf8')
    .digest('hex');
  const token = [...fields, mac].join('.');
  if (!CONTEXT_FORMAT.test(token)) throw new ContextError('서명 값 형식이 틀림');
  return token;
}
