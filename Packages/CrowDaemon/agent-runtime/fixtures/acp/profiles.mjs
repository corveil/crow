// The mock agent's profile, for the shared ACP client's tests (crow#2041).
// It is no agent Crow runs. Grok Build's recordings (fixtures/grok) are read
// with its real one, grok-profile.mjs.

import { defineAcpProfile } from '../../acp-profile.mjs';
import { OPENCODE_CAPABILITIES } from '../../runtime-events.mjs';

/** What the mock can show. `supports_active_steering` follows `steer`. */
const CAPABILITIES = OPENCODE_CAPABILITIES;

export function mockProfile(more = {}) {
  return defineAcpProfile({
    id: 'mock', name: 'Mock', capabilities: CAPABILITIES, launch: ({ env }) => ({ args: ['acp'], env }), versionFloors: ['1.2.0', '2.0.5'],
    signInHelp: 'Run `mock login`.', modes: { default: 'default', plan: 'planning', acceptEdits: 'edits', auto: 'yolo' },
    optionScope: (o) => (o.optionId === 'session' ? 'session' : 'always'), ...more,
  });
}
