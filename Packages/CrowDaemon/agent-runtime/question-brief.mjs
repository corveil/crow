// The ten-second brief (crow#1714): how an SDK session's agent asks the
// operator a question.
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

/** Appended to every runner query's system prompt. */
export const QUESTION_BRIEF_PROMPT = [
  '# Questions the operator answers from Crow\'s Inbox',
  '',
  'The operator may be running many sessions at once and answer this one\'s questions from Crow\'s Inbox, a list of every open question across sessions, without having read this session. So make each question you ask with AskUserQuestion stand on its own. Open its question text with a ten-second brief, a few plain sentences for someone who hasn\'t seen this session: what you are working on, what you found that needs their decision, the options and what each one costs, and the option you recommend and why. Name things in full (the ticket, the PR, the file) rather than "it" or "the earlier approach". Then ask the question. A plan you present with ExitPlanMode opens the same way: a short summary of the goal and the approach before the details.',
].join('\n');

/** The `claude_code` preset with the brief appended: a runner query's system prompt. */
export function briefedSystemPrompt() {
  return { type: 'preset', preset: 'claude_code', append: QUESTION_BRIEF_PROMPT };
}
