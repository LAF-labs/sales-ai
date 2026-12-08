// 칸 암호화. 연락처의 이름·번호와 전사본 본문은 고객사마다, 용도마다 다른 키로 암호화해 둔다.
//   키    HKDF-SHA256(주 키, salt = 'sales-ai/field/v1', info = '<고객사>|<용도>') → 32바이트
//   형식  0x01 | iv(12) | tag(16) | 암호문 (AES-256-GCM, 추가 인증 자료 = '<고객사>|<용도>')
// 다른 고객사나 다른 칸의 암호문을 옮겨 붙이면 열리지 않는다. 주 키는 운영에서 키 관리 서비스가 준다(코드와 레포에 두지 않는다).
import { createCipheriv, createDecipheriv, hkdfSync, randomBytes } from 'node:crypto';

export type FieldPurpose = 'contact.name' | 'contact.phone' | 'contact.email' | 'transcript.body';

const VERSION = 0x01;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export class FieldCipher {
  readonly #master: Buffer;
  readonly #keys = new Map<string, Buffer>();

  constructor(master: Buffer) {
    if (master.length < 32) throw new Error('주 키는 32바이트 이상');
    this.#master = Buffer.from(master);
  }

  #key(tenantId: string, purpose: FieldPurpose): { key: Buffer; aad: Buffer } {
    if (!UUID.test(tenantId)) throw new Error('고객사 id 형식이 틀림');
    const info = `${tenantId}|${purpose}`;
    let key = this.#keys.get(info);
    if (!key) {
      key = Buffer.from(hkdfSync('sha256', this.#master, 'sales-ai/field/v1', info, 32));
      this.#keys.set(info, key);
    }
    return { key, aad: Buffer.from(info, 'utf8') };
  }

  seal(tenantId: string, purpose: FieldPurpose, plain: Buffer): Buffer {
    const { key, aad } = this.#key(tenantId, purpose);
    const iv = randomBytes(12);
    const c = createCipheriv('aes-256-gcm', key, iv);
    c.setAAD(aad);
    const body = Buffer.concat([c.update(plain), c.final()]);
    return Buffer.concat([Buffer.from([VERSION]), iv, c.getAuthTag(), body]);
  }

  open(tenantId: string, purpose: FieldPurpose, sealed: Buffer): Buffer {
    if (sealed.length < 29 || sealed[0] !== VERSION) throw new Error('암호문 형식이 틀림');
    const { key, aad } = this.#key(tenantId, purpose);
    const d = createDecipheriv('aes-256-gcm', key, sealed.subarray(1, 13));
    d.setAAD(aad);
    d.setAuthTag(sealed.subarray(13, 29));
    return Buffer.concat([d.update(sealed.subarray(29)), d.final()]);
  }

  sealText(tenantId: string, purpose: FieldPurpose, text: string): Buffer {
    return this.seal(tenantId, purpose, Buffer.from(text, 'utf8'));
  }

  openText(tenantId: string, purpose: FieldPurpose, sealed: Buffer): string {
    return this.open(tenantId, purpose, sealed).toString('utf8');
  }
}
