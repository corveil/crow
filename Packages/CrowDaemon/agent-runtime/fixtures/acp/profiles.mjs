// Profiles for the shared ACP client's tests (crow#2041). None is an agent
// Crow runs: `mockProfile` is for mock-agent.mjs, and `recordedProfile` has
// just enough of Grok Build's own ways to read its recordings
// (fixtures/grok). Grok Build's real profile is crow#2042's.

import { defineAcpProfile } from '../../acp-profile.mjs';
import { failureOf } from '../../acp-events.mjs';
import { OPENCODE_CAPABILITIES } from '../../runtime-events.mjs';

/** What the mock and the recorded agent can show. `supports_active_steering` follows `steer`. */
const CAPABILITIES = OPENCODE_CAPABILITIES;

const isRecord = (v) => !!v && typeof v === 'object' && !Array.isArray(v);

export function mockProfile(more = {}) {
  return defineAcpProfile({
    id: 'mock', name: 'Mock', capabilities: CAPABILITIES, launch: ({ env }) => ({ args: ['acp'], env }), versionFloors: ['1.2.0', '2.0.5'],
    signInHelp: 'Run `mock login`.', modes: { default: 'default', plan: 'planning', acceptEdits: 'edits', auto: 'yolo' },
    optionScope: (o) => (o.optionId === 'session' ? 'session' : 'always'), ...more,
  });
}

const STATUS = { completed: 'completed', failed: 'failed' };

export function recordedProfile(more = {}) {
  return defineAcpProfile({
    id: 'recorded', name: 'Recorded', capabilities: CAPABILITIES, launch: ({ env }) => ({ env }), rejectionEndsTurn: true,
    versionFloors: ['1.0.122', '2.0.31'], versionOf: (answer) => (isRecord(answer._meta) ? answer._meta.agentVersion : null),
    modes: { default: 'default', plan: 'plan' },
    brief: (text) => ({ _meta: { rules: text } }),
    steer: ({ sessionId, commandId, prompt }) => ['_x.ai/interject', { sessionId, text: prompt.filter((b) => b.type === 'text').map((b) => b.text).join('\n'), interjectionId: commandId }],
    requestSession: (p) => isRecord(p.toolCall) && isRecord(p.toolCall._meta) ? p.toolCall._meta['x.ai/requestingSessionId'] : null,
    optionScope: (o) => (/session/.test(o.optionId) ? 'session' : 'always'),
    eventId: (p) => (isRecord(p._meta) ? p._meta.eventId : null),
    timeOf: (p) => (isRecord(p._meta) ? p._meta.agentTimestampMs : null),
    messageId: (u) => u.messageId || (isRecord(u._meta) ? u._meta.messageId : null),
    usage: (answer) => {
      const u = isRecord(answer) && isRecord(answer._meta) ? answer._meta.usage : null;
      return u ? { input: u.inputTokens, read: u.cachedReadTokens, write: u.cacheCreationTokens, output: u.outputTokens, reasoning: u.reasoningTokens } : null;
    },
    failure: (e) => (isRecord(e.data) && e.data.http_status ? failureOf({ status: e.data.http_status, code: e.code, message: e.rpcText }) : null),
    tool: (call) => {
      const own = isRecord(call._meta) && isRecord(call._meta['x.ai/tool']) ? call._meta['x.ai/tool'] : {};
      const out = { name: own.name };
      if (own.name === 'spawn_subagent' || own.name === 'Task') out.kind = 'task';
      if (isRecord(call.rawOutput) && Number.isInteger(call.rawOutput.exit_code)) out.exitCode = call.rawOutput.exit_code;
      return out;
    },
    read: (method, p) => {
      const u = isRecord(p.update) ? p.update : {};
      const facts = [];
      if (method === 'session/update' && isRecord(u._meta) && u._meta.taskCallId) facts.push({ type: 'subagent', session: p.sessionId, call: u._meta.taskCallId });
      if (method === 'session/update' && isRecord(u.rawOutput) && u.rawOutput.subagent_id) facts.push({ type: 'subagent', session: u.rawOutput.subagent_id, parent: p.sessionId, call: u.toolCallId });
      if (u.sessionUpdate === 'subagent_spawned') facts.push({ type: 'subagent', session: u.child_session_id, parent: p.sessionId });
      if (u.sessionUpdate === 'subagent_finished') facts.push({ type: 'subagent_ended', session: u.child_session_id, status: STATUS[u.status] || 'cancelled' });
      if (u.sessionUpdate === 'auto_compact_completed') facts.push({ type: 'compacted' });
      if (u.sessionUpdate === 'retry_state') facts.push({ type: 'notice', level: 'warning', code: 'api_retry', text: 'Trying again.' });
      if (u.sessionUpdate === 'turn_completed' && u.stop_reason === 'interrupted') facts.push({ type: 'turn_ended', status: 'interrupted' });
      return facts;
    },
    requests: {
      '_x.ai/exit_plan_mode': (p) => ({
        kind: 'permission', callId: p.toolCallId, toolName: 'exit_plan_mode', reason: p.planContent || 'No plan was written.', offered: ['accept', 'decline', 'cancel'],
        supportsFeedback: true,
        answer: (decision, { feedback } = {}) => ({ result: { outcome: decision === 'accept' ? 'approved' : 'cancelled', feedback }, decision, ...(decision === 'cancel' ? { interrupt: true } : {}) }),
      }),
      '_x.ai/ask_user_question': (p) => ({
        kind: 'user_input', callId: p.toolCallId, toolName: 'question',
        questions: (p.questions || []).map((q, i) => ({ id: `q${i}`, question: q.question, multi_select: q.multiSelect === true, options: (q.options || []).map((o) => ({ label: o.label, description: o.description })) })),
        answer: (decision, { answers } = {}) => (decision === 'accept'
          ? { result: { outcome: 'accepted', answers: Object.fromEntries((p.questions || []).map((q, i) => [q.question, answers[`q${i}`]])) }, answers }
          : { result: { outcome: 'cancelled' }, decision, ...(decision === 'cancel' ? { interrupt: true } : {}) }),
      }),
    },
    ...more,
  });
}
