'use strict';
// Crow web UI — webhooks for finished sessions (ADR 0054): the choices shared by
// Settings → Notifications → Webhooks and a session's menu, and that menu's
// dialog. crowd never sends an address or a header's value here.

const WEBHOOKS_FLAG_KEY = 'session.webhooks';
let webhooksOn = false;

// The trial's state, from `list-sessions`.
function webhooksOnFlags(flags) {
  webhooksOn = !!(flags && flags[WEBHOOKS_FLAG_KEY] === true);
}

// A route's select. `inherit` is what no route of its own means there, and
// `value` the stored route, or nothing.
function webhookSelect(webhooks, value, inherit, label) {
  const pick = el('select', 'st-select');
  pick.setAttribute('aria-label', label);
  const add = (v, text) => {
    const o = el('option', null, text);
    o.value = v;
    pick.appendChild(o);
  };
  add('inherit', inherit);
  for (const w of webhooks) add(w.name, w.name);
  // The default has nothing wider to turn off.
  if (label !== 'Default webhook') add('off', 'Send nothing');
  pick.value = value || 'inherit';
  return pick;
}

const WEBHOOK_FROM = { session: 'this session', repo: 'its repo', workspace: 'its workspace', default: 'the default' };

async function chooseSessionWebhook(s) {
  let state;
  try { state = await rpc('webhook-list', { session_id: s.id }); } catch (e) {
    alertModal('Webhooks are unavailable: ' + ((e && e.message) || e));
    return;
  }
  if (!state.webhooks.length) {
    alertModal('No webhooks yet. Add one in Settings → Notifications → Webhooks.');
    return;
  }
  const body = el('div', 'webhook-dialog');
  const now = state.resolved;
  body.appendChild(el('div', 'webhook-now', !now.from ? 'Its replies go nowhere now.'
    : (now.webhook ? 'Its replies go to ' + now.webhook : 'Its replies go nowhere') + ', set by ' + WEBHOOK_FROM[now.from] + '.'));
  const own = Object.entries(state.routes.sessions).find(([id]) => id.toLowerCase() === s.id.toLowerCase());
  const pick = webhookSelect(state.webhooks, own && own[1],
    s.kind === 'manager' ? 'None (a Manager follows only its own)' : 'Follow its repo, workspace or the default',
    'Webhook for ' + s.name);
  body.appendChild(pick);
  if (!await modalDialog({ title: 'Webhook for ' + s.name, body, okLabel: 'Save' })) return;
  try { await rpc('webhook-route', { session_id: s.id, to: pick.value }); } catch (e) {
    alertModal('The webhook wasn’t changed: ' + ((e && e.message) || e));
  }
}

function webhookMenuItem(s) {
  return webhooksOn ? { label: 'Webhook…', action: () => chooseSessionWebhook(s) } : null;
}
