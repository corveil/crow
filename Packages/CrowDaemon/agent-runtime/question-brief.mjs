// What Crow tells an SDK session's agent about the view the operator reads:
// the ten-second brief (crow#1714), how to ask the operator a question, and
// how to show an image in a message.
//
// The web UI's Inbox lists every open question and approval across the
// machine's SDK sessions, so the operator often answers one without having
// read its session. The runner's query appends this paragraph to the
// `claude_code` system prompt (`runnerQueryOptions`), so each question opens
// with the context someone needs to answer it: what the session is doing,
// what it found, the options and a recommendation.
//
// Option order and labels are left to Claude Code's own AskUserQuestion tool
// description, which already asks for the recommended option first, marked
// "(Recommended)", and for each option's description to say what choosing it
// does. Repeating that here would cost tokens on every query.
//
// No imports: runner-core.mjs imports this file, and the build imports
// runner-core.mjs with plain `node`.

/**
 * How to show an image in a message, for every harness. The web UI draws an
 * image from the session's artifact folder and no other (agent-timeline.js
 * `agentArtifactFile`), and reads the variable's name as that folder.
 */
export const IMAGE_PROMPT = [
  '# Images in your messages',
  '',
  'The operator sees an image or video where you put it in a message, also while you are still working. When you make a screenshot, chart, diagram or recording worth seeing, copy it into the folder `$CROW_ARTIFACTS_DIR` under a clear file name without spaces, then embed it with Markdown image syntax and that same path, with the variable\'s name as written: `![What it shows]($CROW_ARTIFACTS_DIR/after.png)`. An image anywhere else, on disk or on the web, isn\'t shown.',
].join('\n');

/** Appended to every runner query's system prompt. */
export const QUESTION_BRIEF_PROMPT = [
  '# Questions the operator answers from Crow\'s Inbox',
  '',
  'The operator may be running many sessions at once and answer this one\'s questions from Crow\'s Inbox, a list of every open question across sessions, without having read this session. So make each question you ask with AskUserQuestion stand on its own. Open its question text with a ten-second brief, a few plain sentences for someone who hasn\'t seen this session: what you are working on, what you found that needs their decision, the options and what each one costs, and the option you recommend and why. Name things in full (the ticket, the PR, the file) rather than "it" or "the earlier approach". Then ask the question. A plan you present with ExitPlanMode opens the same way: a short summary of the goal and the approach before the details.',
].join('\n');

/** The `claude_code` preset with the brief and the image paragraph appended: a runner query's system prompt. */
export function briefedSystemPrompt() {
  return { type: 'preset', preset: 'claude_code', append: `${QUESTION_BRIEF_PROMPT}\n\n${IMAGE_PROMPT}` };
}

// --- Codex (crow#1870, ADR 0042 decision 5) --------------------------------
//
// Codex has no system prompt to append to: the brief goes as `turn/start`'s
// `additionalContext` (codex-bridge.mjs), with the session's facts after it.
// Codex asks through its approvals (a command's or a change's justification)
// and, in plan mode, its question tool, not AskUserQuestion, so its wording
// names neither tool.

/** The ten-second brief, in Codex's terms. */
export const CODEX_QUESTION_BRIEF = [
  '# Questions the operator answers from Crow\'s Inbox',
  '',
  'The operator may be running many sessions at once and answer this one\'s questions and approvals from Crow\'s Inbox, a list of every open question across sessions, without having read this session. So make each question you ask stand on its own. Open it with a ten-second brief, a few plain sentences for someone who hasn\'t seen this session: what you are working on, what you found that needs their decision, the options and what each one costs, and the option you recommend and why. Name things in full (the ticket, the PR, the file) rather than "it" or "the earlier approach". Then ask the question. When you ask to run a command or make a change that needs approval, its justification says why in the same plain terms.',
].join('\n');

/** What each permission mode lets the agent do, in the session facts. */
const CODEX_MODE_FACTS = {
  plan: 'Plan. The workspace is read-only: investigate and propose a plan, and don\'t change files.',
  default: 'Supervised. You can edit files in the workspace; anything outside the sandbox asks the operator first.',
  acceptEdits: 'Supervised. You can edit files in the workspace; anything outside the sandbox asks the operator first.',
  auto: 'Auto. You can edit files in the workspace; anything outside the sandbox goes to Codex\'s automatic reviewer.',
  dontAsk: 'Don\'t ask. You can edit files in the workspace; anything outside the sandbox is declined without asking, so find another way.',
};

/**
 * Crow's runtime brief for a Codex turn: the question brief, then the
 * session's facts. It changes with the mode, and the bridge sends it again
 * only then.
 */
export function codexBrief({ permissionMode = 'default' } = {}) {
  const fact = CODEX_MODE_FACTS[permissionMode] || CODEX_MODE_FACTS.default;
  return [
    CODEX_QUESTION_BRIEF,
    '',
    IMAGE_PROMPT,
    '',
    '# This session',
    '',
    `This is a Crow session: the operator follows it in Crow's SDK view. Permission mode: ${fact}`,
  ].join('\n');
}

// --- OpenCode (crow#2036, ADR 0050) -----------------------------------------
//
// OpenCode keeps the brief as one of the session's instruction entries
// (opencode-bridge.mjs), which it puts in the system prompt. It says nothing
// about the permission mode: OpenCode's own agents and refusals do, and the
// entry then never has to change with it.

/** The ten-second brief, in OpenCode's terms. */
export const OPENCODE_BRIEF = [
  '# Questions the operator answers from Crow\'s Inbox',
  '',
  'This is a Crow session: the operator follows it in Crow\'s SDK view. They may be running many sessions at once and answer this one\'s questions and approvals from Crow\'s Inbox, a list of every open question across sessions, without having read this session. So make each question you ask with the question tool stand on its own. Open its question text with a ten-second brief, a few plain sentences for someone who hasn\'t seen this session: what you are working on, what you found that needs their decision, the options and what each one costs, and the option you recommend and why. Name things in full (the ticket, the PR, the file) rather than "it" or "the earlier approach". Then ask the question. A plan you propose opens the same way: a short summary of the goal and the approach before the details.',
  '',
  'The operator can decline an approval with a message. Read it, and do what it says.',
  '',
  IMAGE_PROMPT,
].join('\n');

// --- Agents over ACP (crow#2041, ADR 0050) -----------------------------------
//
// One text for every agent behind the shared client, so it names no tool and
// no permission mode. How it gets there is the agent's: a field of its own,
// ACP's `systemPrompt`, or a text block (acp-bridge.mjs). It doesn't say that
// a declined approval can carry a message, since ACP has no field for one.

/** The ten-second brief, for an agent driven over ACP. */
export const ACP_BRIEF = [
  '# Questions the operator answers from Crow\'s Inbox',
  '',
  'This is a Crow session: the operator follows it in Crow\'s SDK view. They may be running many sessions at once and answer this one\'s questions and approvals from Crow\'s Inbox, a list of every open question across sessions, without having read this session. So make each question you ask stand on its own. Open it with a ten-second brief, a few plain sentences for someone who hasn\'t seen this session: what you are working on, what you found that needs their decision, the options and what each one costs, and the option you recommend and why. Name things in full (the ticket, the PR, the file) rather than "it" or "the earlier approach". Then ask the question. A plan you propose opens the same way: a short summary of the goal and the approach before the details.',
  '',
  IMAGE_PROMPT,
].join('\n');
