// Google Antigravity's profile for the shared ACP client (crow#2044, ADR 0050
// decision 2): what `agy acp` does its own way. What each part rests on was
// seen on 1.6.1 and 1.6.5 (docs/agent-harness-matrix.md, "Antigravity over
// ACP"), where the model was a script unless that page says otherwise.
//
// - **The brief** goes in `_meta.antigravity.systemPrompt.append`, each time a
//   session is made or opened. It joins the system prompt and outlives a
//   compaction, which `agy` doesn't report. It doesn't advertise ACP's own
//   `systemPrompt`, and ignored it.
// - **A failed turn ends with `end_turn`**, after a message that starts with
//   "⚠ agent executor error:". `turnEnd` reads that. A turned-down approval
//   ends the turn the same way.
// - **It starts turns by itself**: when a daemon ends, or on a schedule. Their
//   end isn't sent, so the client's guess applies (acp-events.mjs).
// - **A steer is another `session/prompt`** (`promptsJoin`).
// - **A subagent's calls come under the main session's id**, with the
//   subagent's own in front of the call id. Only calls that ask come at all.
//   Crow shows those, and doesn't read `agy`'s database for the rest.
// - **It has no lock on a conversation** (`oneProcess`).
// - **No gateway.** `agy` takes one that speaks Gemini's format. Crow has no
//   relay for that, and a command `agy` runs could read a key it was given.
// - **Its sign-in stays its own.** Crow asks only whether there is one
//   (antigravity-account.mjs), and never reads its files.
//
// `auto` is left out: its commands run unasked in a sandbox, but its file tools
// aren't in it, and a work session has no setting that allows that.

import { failureOf } from './acp-events.mjs';
import { defineAcpProfile } from './acp-profile.mjs';
import { ANTIGRAVITY_VERSION_FLOOR } from './antigravity-versions.mjs';
import { ANTIGRAVITY_CAPABILITIES } from './runtime-events.mjs';

export const ANTIGRAVITY_SIGN_IN_HELP = 'Run `agy login` in a terminal, then send your message again.';

const ERROR_RE = /^\s*⚠ agent executor error:\s*([\s\S]*)$/;
/** `<the subagent's conversation>:<the call>`. */
const SUBAGENT_CALL_RE = /^([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}):\S+$/i;
/** What `agy` puts before a command's own output. The exit code is a field of its own. */
const OUTPUT_HEAD_RE = /^(?:Duration: [^\n]*\n)?Command exited with code -?\d+\.\n\nCommand output:\n/;

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function str(v) { return typeof v === 'string' ? v : ''; }

/** `agy` itself updates when it starts, unless it is told not to. */
export function antigravityEnv(env) { return { ...env, AGY_CLI_DISABLE_AUTO_UPDATE: 'true' }; }

function subagentOf(callId) { const m = SUBAGENT_CALL_RE.exec(str(callId)); return m ? m[1] : null; }

function read(method, p) {
  const session = method === 'session/update' && isRecord(p.update) ? subagentOf(p.update.toolCallId) : null;
  return session ? [{ type: 'subagent', session, parent: p.sessionId }] : [];
}

function tool(call) {
  const raw = isRecord(call.rawInput) ? call.rawInput : {};
  const result = isRecord(call.rawOutput) ? call.rawOutput : {};
  if (call.name === 'invoke_subagent') {
    const { Prompt: prompt, Role: role, TypeName: type, ...rest } = raw;
    return { kind: 'task', input: { ...rest, description: str(role) || 'Subagent', prompt: str(prompt), subagent_type: str(type) } };
  }
  const out = {};
  if (str(raw.CommandLine)) {
    const { CommandLine: command, toolSummary, ...rest } = raw;
    out.input = { ...rest, command, ...(str(toolSummary) ? { description: toolSummary } : {}) };
  } else if (str(raw.Path)) {
    const { Path: path, ...rest } = raw;
    out.input = { ...rest, file_path: path };
  }
  if (Number.isInteger(result.exit_code)) {
    out.exitCode = result.exit_code;
    if (typeof result.output === 'string') out.output = result.output.replace(OUTPUT_HEAD_RE, '').replaceAll('\r\n', '\n');
  }
  return out;
}

/** An error from the model comes as text, with its status in words. Any other error of the agent's has none. */
function turnEnd({ lastChunk, declined }) {
  const error = ERROR_RE.exec(lastChunk);
  if (error) {
    const text = error[1].trim();
    const status = /\bError (\d{3})\b/.exec(text);
    return { failure: failureOf({ status: status ? Number(status[1]) : null, code: 'agent_executor_error', message: text || 'Antigravity gave no reason.' }) };
  }
  return declined ? { declined: true } : null;
}

/** `inputTokens` leaves out what was cached. A subagent's tokens aren't in any of these. */
function usage(answer) {
  const u = isRecord(answer) ? answer.usage : null;
  if (!isRecord(u)) return null;
  const n = (v) => (Number.isFinite(v) && v > 0 ? v : 0);
  return { input: n(u.inputTokens) + n(u.cachedReadTokens), read: n(u.cachedReadTokens), write: n(u.cachedWriteTokens), output: n(u.outputTokens), reasoning: n(u.thoughtTokens) };
}

export const antigravityProfile = defineAcpProfile({
  id: 'antigravity', name: 'Antigravity', capabilities: ANTIGRAVITY_CAPABILITIES, versionFloors: [ANTIGRAVITY_VERSION_FLOOR],
  signInHelp: ANTIGRAVITY_SIGN_IN_HELP,
  launch: ({ env }) => ({ args: ['acp'], env: antigravityEnv(env) }),
  modes: { default: 'default', plan: 'plan', acceptEdits: 'accept-edits' },
  brief: (text) => ({ _meta: { antigravity: { systemPrompt: { append: text } } } }),
  rejectionEndsTurn: true, promptsJoin: true, startsTurns: true, subagentCallsReturn: true, oneProcess: true,
  sessionOf: (p) => (isRecord(p.update) ? subagentOf(p.update.toolCallId) : null),
  requestSession: (p) => subagentOf(isRecord(p.toolCall) ? p.toolCall.toolCallId : p.toolCallId),
  // It puts an optional "Other" beside each question.
  ownWordsField: (key) => (/^q\d+$/.test(key) ? `${key}_other` : null),
  leftRunning: (call) => isRecord(call.rawInput) && call.rawInput.IsDaemon === true,
  read, tool, turnEnd, usage,
});
