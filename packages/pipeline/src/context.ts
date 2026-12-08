// 워커는 고객사마다 시스템 컨텍스트(구성원 없음, 역할 system)로 거래를 연다.
import type { TenantContext } from '@sales-ai/db';

export const systemContext = (tenantId: string): TenantContext => ({ tenantId, membershipId: null, role: 'system' });
