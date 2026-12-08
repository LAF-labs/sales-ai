// 관문 A(코드): 미연결이거나 15초 미만인 통화는 시도로만 남기고 더 돌지 않는다. 모델 원가 0원.
import type { Stage } from '../stage.ts';
import { okOutcome, skipOutcome } from '../stage.ts';
import type { CallInfo } from '../read.ts';

export const GATE_A_MIN_SECONDS = 15;

export interface GateAOut {
  readonly proceed: true;
}

export const gateA: Stage<{ call: CallInfo }, GateAOut> = {
  name: 'gate_a',
  version: 1,
  hashInput: ({ call }) => ({ connected: call.connected, talk: call.talkSeconds, min: GATE_A_MIN_SECONDS }),
  async run({ call }) {
    if (call.connected !== true) return skipOutcome('gate_a:not_connected');
    if ((call.talkSeconds ?? 0) < GATE_A_MIN_SECONDS) return skipOutcome('gate_a:short');
    return okOutcome({ proceed: true });
  },
  persist: async () => null,
  load: async () => ({ proceed: true }),
};
