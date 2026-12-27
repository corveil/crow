'use strict';
// Gives a test's `list-sessions` rows the `needs_you` crowd would send with
// them (`SessionNeeds.swift`, crow#1987), worked out from the row's own fields.
// The page never does this itself: it shows what crowd says. A row that brings
// its own `needs_you` keeps it.
const made = new WeakSet();
const REQUEST = { question: 'The agent asked a question.', approval: 'The agent waits for approval.',
  plan: 'The agent has a plan for you to approve.' };

function needsOf(s) {
  const out = [];
  const need = (kind, message, since) => out.push({ kind, message, since: since || null });
  if (s.status === 'completed' || s.status === 'archived') {
    if (s.review_failure) need('review_failed', 'The review ended with no verdict: ' + s.review_failure);
    return out;
  }
  const pending = s.pending_request;
  const attention = s.attention;
  if (s.agent_state === 'exited') need('agent_exited', 'The agent isn’t running.');
  else if (pending) {
    const kind = pending.kind === 'user_input' ? 'question' : pending.tool_name === 'ExitPlanMode' ? 'plan' : 'approval';
    need(kind, REQUEST[kind], pending.since);
  } else if (attention && !/idle/i.test(attention)) {
    const kind = attention === 'question' ? 'question' : attention === 'permission_prompt' ? 'approval' : 'attention';
    need(kind, REQUEST[kind] || 'The agent raised something.');
  } else if (s.agent_runtime === 'sdk' && s.last_error_class && s.activity === 'waiting' && !s.usage_limit) {
    need('run_failed', 'The agent’s last run failed.');
  }
  if (s.kind === 'manager') return out;
  if (s.merge_ask) need('merge_ask', s.merge_ask.message, s.merge_ask.since);
  if (s.review_prompt_stop) need('review_stopped', s.review_prompt_stop.message, s.review_prompt_stop.since);
  if (Array.isArray(s.pr_offers) && s.pr_offers.length) need('second_pr', 'PR #' + s.pr_offers[0].number + ' isn’t watched.', s.pr_offers[0].since);
  return out;
}

function withNeeds(s) {
  if (!s || (s.needs_you && !made.has(s.needs_you))) return s;
  s.needs_you = needsOf(s);
  made.add(s.needs_you); // the array, so a copy of the row is worked out again
  return s;
}

module.exports = { withNeeds, withNeedsAll: (list) => (list || []).map(withNeeds) };
