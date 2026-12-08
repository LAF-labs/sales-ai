import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { CONTEXT_FORMAT, ContextError, signContext } from '../src/index.ts';

const key = { id: 1, secret: Buffer.alloc(32, 7) };
const tenant = 'a0000000-0000-0000-0000-000000000001';
const member = 'a0000000-0000-0000-0000-0000000000a1';
const binding = { pid: 4242, xactUs: '1796725189085123' };

test('서명 값은 DB의 형식과 서명 방식을 따른다', () => {
  const token = signContext(key, { tenantId: tenant, membershipId: member, role: 'rep' }, binding);
  assert.match(token, CONTEXT_FORMAT);
  const parts = token.split('.');
  assert.deepEqual(parts.slice(0, 5), ['v1', '1', tenant, member, 'rep']);
  const want = createHmac('sha256', key.secret)
    .update(`v1|1|${tenant}|${member}|rep|4242|1796725189085123`)
    .digest('hex');
  assert.equal(parts[5], want);
});

test('구성원이 없으면 그 칸은 빈 값이다', () => {
  const token = signContext(key, { tenantId: tenant, membershipId: null, role: 'system' }, binding);
  assert.equal(token.split('.')[3], '');
});

test('대문자 id는 소문자로 맞춘다(DB의 uuid 글자와 같아야 서명이 맞는다)', () => {
  const a = signContext(key, { tenantId: tenant.toUpperCase(), membershipId: member, role: 'rep' }, binding);
  const b = signContext(key, { tenantId: tenant, membershipId: member, role: 'rep' }, binding);
  assert.equal(a, b);
});

test('연결이나 거래가 다르면 서명이 다르다', () => {
  const ctx = { tenantId: tenant, membershipId: member, role: 'rep' as const };
  const a = signContext(key, ctx, binding);
  assert.notEqual(a, signContext(key, ctx, { pid: 4243, xactUs: binding.xactUs }));
  assert.notEqual(a, signContext(key, ctx, { pid: 4242, xactUs: '1796725189085124' }));
});

test('잘못된 입력은 서명하지 않는다', () => {
  assert.throws(() => signContext(key, { tenantId: "x'; set role postgres; --", membershipId: null, role: 'system' }, binding), ContextError);
  assert.throws(() => signContext(key, { tenantId: tenant, membershipId: null, role: 'rep' }, binding), ContextError);
  assert.throws(() => signContext(key, { tenantId: tenant, membershipId: null, role: 'root' as never }, binding), ContextError);
  assert.throws(() => signContext({ id: 1, secret: Buffer.alloc(16) }, { tenantId: tenant, membershipId: null, role: 'system' }, binding), ContextError);
  assert.throws(() => signContext(key, { tenantId: tenant, membershipId: null, role: 'system' }, { pid: 1, xactUs: '1; drop' }), ContextError);
});
