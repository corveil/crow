'use strict';
// Crow web UI — which machine a new Manager runs on (crow#1832), behind the
// `machines.picker` trial flag: the New Manager dialog's Host field
// (sidebar-chrome.js builds the dialog, this file the field), ⌘⇧H to cycle
// it, and the toast naming the machine the Manager went to. The new-session
// draft (quick-spawn.js) gets the same field for `spawn-child` (crow#1941).
//
// The flag's state rides `list-sessions` (`flags['machines.picker']`), so
// `crow flag on|off` shows within one poll. Off, the dialog is as it was.
const MACHINES_PICKER_FLAG_KEY = 'machines.picker';
let machinesPickerOn = false;

function machinePickerOnFlags(flags) {
  const was = machinesPickerOn;
  machinesPickerOn = !!(flags && flags[MACHINES_PICKER_FLAG_KEY] === true);
  // The new-session draft's Host select comes and goes with it (crow#1941).
  if (was !== machinesPickerOn && typeof quickSpawnRerender === 'function') quickSpawnRerender();
}

// Sending a Manager to another machine spends the workspace gateway's Corveil
// key, so crowd takes it only from a browser on the machine itself.
const MACHINE_HOST_LOCAL_ONLY = 'only from a browser on this machine';
// The longest first message Corveil's dispatch queues (crowd checks it too).
const MACHINE_DISPATCH_PROMPT_MAX_BYTES = 16 * 1024;

// A string's size in UTF-8 bytes, as Corveil counts it.
function machinePromptBytes(text) {
  let n = 0;
  for (const ch of String(text || '')) {
    const c = ch.codePointAt(0);
    n += c < 0x80 ? 1 : c < 0x800 ? 2 : c < 0x10000 ? 3 : 4;
  }
  return n;
}

// The note for this machine, by why Automatic passes it over: a sentence each,
// since the short skip text doesn't read after "This machine is".
const MACHINE_HERE_NOTES = {
  busy: 'This machine is over 95% CPU now.',
  low_memory: 'This machine is low on memory now.',
  manual_only: 'This machine is set to Manual only, so Automatic passes it over.',
  no_sample: 'This machine has no load sample yet, so Automatic passes it over.',
  stale_sample: 'This machine’s load sample is out of date, so Automatic passes it over.',
  future_sample: 'This machine’s load sample is dated in the future, so Automatic passes it over.',
};

// Reasons the first message field fixes: such a machine stays selectable, and
// Create says what to type (`problem()`), with the cursor in the message.
const MACHINE_SKIPS_FIXED_HERE = new Set(['needs_prompt', 'prompt_too_long']);

// The Host select's options from a `machines-list` answer: Automatic, this
// machine, then each other machine once. `list` null (not asked yet, or it
// failed) leaves Automatic and this machine. A machine that can't take the
// session is disabled with its reason, unless the first message is what it
// lacks. This machine never is: it starts the session itself, so its load is
// shown, not held against you.
function machineHostOptions(list, isLocal) {
  const rows = (list && Array.isArray(list.machines)) ? list.machines : [];
  const here = rows.find((m) => m.this_machine) || null;
  const out = [];
  let autoReason = null;
  if (!isLocal) autoReason = MACHINE_HOST_LOCAL_ONLY;
  else if (list && !list.auto && list.auto_error) autoReason = 'no machine fits';
  out.push({
    value: 'auto', label: 'Automatic', disabled: !!autoReason, reason: autoReason,
    title: (list && list.auto_error) || autoReason || '',
  });
  const hereNote = here && here.skip_text ? here.skip_text : null;
  out.push({
    value: 'this', label: 'This machine' + (here && here.label ? ' (' + here.label + ')' : ''),
    disabled: false, reason: hereNote, title: hereNote || '', skip: here ? here.skip : null,
  });
  const seen = new Set();
  for (const m of rows) {
    const uid = String(m.machine_uid || '');
    const key = uid.toLowerCase();
    if (!uid || m.this_machine || seen.has(key)) continue;
    seen.add(key);
    let reason = null;
    let disabled = false;
    if (m.pickable === false && !MACHINE_SKIPS_FIXED_HERE.has(m.skip)) {
      reason = m.skip_text || m.skip || 'can’t take it'; disabled = true;
    } else if (!isLocal) { reason = MACHINE_HOST_LOCAL_ONLY; disabled = true; }
    else if (m.skip_text) reason = m.skip_text;  // Manual only, no sample, a first message: still yours to pick
    out.push({ value: uid, label: m.label || uid, disabled, reason, title: reason || '', machine: m });
  }
  return out;
}

// The Host field for the New Manager dialog: the select, a note under it, and
// the first message another machine needs. `context()` gives the dialog's
// {workspace, agent}; `refresh()` re-reads the machines for them and for the
// first message as typed (none, up to 16 KB, or longer), so the note, the
// greyed-out machines and Automatic match what Create will do. Typing that
// moves the message across one of those lines asks again.
//
// `cfg` fits it to the new-session draft (crow#1941):
//   - `prompt`: the draft's own prompt box, read as the first message, in
//     place of a box of the field's own;
//   - `listParams`: what `machines-list` is asked besides the workspace, the
//     agent and the message (default `{ mode: 'manager' }`);
//   - `noun`, `action`: what the button makes and its label ('Manager',
//     'Create' by default);
//   - `ticketless`: a ticketless session, which Automatic never sends to
//     another machine, and which one picked by hand starts only with what it
//     doesn't advertise;
//   - `picked`, `onPick`: a host picked by hand that outlives the field. The
//     draft's card is built again whenever its pane is (crow#1941), so it
//     keeps the pick (`{ value, label, machine }`) and hands it back.
//
// Whether this browser is local is read when the options are worked out, not
// once: the draft can be drawn before `loadUIConfig` knows, and `sync()`
// works them out again once it does.
function machineHostField(context, cfg) {
  const c = cfg || {};
  const noun = c.noun || 'Manager';
  const action = c.action || 'Create';
  const localNow = () => typeof uiConfig !== 'undefined' && !!(uiConfig && uiConfig.isLocal);
  let isLocal = localNow();  // what `options` were worked out for
  const select = el('select', 'text-prompt-input machine-host-select');
  select.setAttribute('aria-label', 'Host');
  const note = el('div', 'new-manager-hint machine-host-note');
  const ownPrompt = !c.prompt;
  const prompt = c.prompt || el('textarea', 'text-prompt-input machine-host-prompt');
  if (ownPrompt) {
    prompt.rows = 3;
    prompt.placeholder = 'What the Manager starts on. Another machine needs one.';
  }
  let list = null;
  let listError = null;
  let seq = 0;
  let asked = null;     // the message's state last asked for
  let answered = null;  // the message's state `list` answers for
  const seed = c.picked && c.picked.value ? c.picked : null;
  let userPicked = !!seed;  // a host chosen by hand stays chosen
  // That host's option, for when an answer leaves it out.
  let picked = seed ? { value: seed.value, label: seed.label || seed.value, machine: seed.machine } : null;
  let options = optionsFor(null);

  // A host chosen by hand that an answer doesn't list (the gateway didn't
  // answer, or the machine went away) stays in the select, greyed out, so it
  // is never swapped for another without you choosing again. Until a listing
  // answers, it is being asked for, not missing from one.
  function keepPicked(opts) {
    if (!userPicked || !picked || opts.some((o) => o.value === picked.value)) return opts;
    const checking = answered === null && !listError;
    const reason = checking ? 'checking' : 'not listed';
    return opts.concat([{
      value: picked.value, label: picked.label, disabled: true, reason, title: reason, checking,
      machine: picked.machine,
    }]);
  }

  // The options for `res` (null: none yet), as this browser is now.
  function optionsFor(res) {
    isLocal = localNow();
    return keepPicked(machineHostOptions(res, isLocal));
  }

  function choose() {
    userPicked = true;
    const o = selected();
    picked = o ? { value: o.value, label: o.label, machine: o.machine } : null;
    if (c.onPick) c.onPick(picked);
  }

  // What the server needs to know about the first message.
  function messageState() {
    const text = prompt.value.trim();
    if (!text) return 'none';
    return machinePromptBytes(text) > MACHINE_DISPATCH_PROMPT_MAX_BYTES ? 'long' : 'ok';
  }

  function selected() { return options.find((o) => o.value === select.value) || null; }
  function remote(o) { return !!o && o.value !== 'auto' && o.value !== 'this'; }
  // Why Create waits for a host chosen by hand that can't take it now.
  function unavailable(o) {
    if (o.checking) return 'Asking whether ' + o.label + ' can take it. Press ' + action + ' again in a moment.';
    const why = o.value === 'auto' && list && list.auto_error ? list.auto_error
      : o.label + ' isn’t available now (' + (o.reason || 'unavailable') + ')';
    return why + '. Pick another host, or press ' + action + ' to ask again.';
  }

  function paint() {
    // A pick handed in (`cfg.picked`) is the select's before its first paint.
    const keep = userPicked && picked ? picked.value : select.value;
    select.replaceChildren();
    for (const o of options) {
      const opt = el('option', null, o.label + (o.reason ? ' — ' + o.reason : ''));
      opt.value = o.value;
      opt.disabled = !!o.disabled;
      if (o.title) opt.title = o.title;
      select.appendChild(opt);
    }
    const kept = options.find((o) => o.value === keep);
    const still = kept && !kept.disabled ? kept : null;
    const auto = options.find((o) => o.value === 'auto' && !o.disabled);
    if (userPicked && kept) {
      // Chosen by hand: it stays, greyed out if it can't take it now, and
      // Create waits until you pick again or it can.
      select.value = kept.value;
    } else {
      // Automatic is the default: back to it once it can take the Manager.
      select.value = still && !auto ? still.value : (auto ? 'auto' : 'this');
    }
    sayNote();
  }

  function sayNote(problem) {
    const o = selected();
    const stuck = !!o && !!o.disabled;
    note.classList.toggle('machine-host-problem', !!problem || stuck);
    if (problem) { note.textContent = problem; return; }
    const blank = !prompt.value.trim();
    let text = '';
    if (listError) text = 'Couldn’t list your other machines: ' + listError + '. ';
    if (stuck) {
      text += unavailable(o);
    } else if (o && o.value === 'auto') {
      const auto = list && list.auto;
      if (answered !== null && answered !== messageState()) {
        // Asked again; until it answers, say nothing that may not hold.
        text += 'Automatic picks the least-loaded machine that can take it when you ' + action.toLowerCase() + ' it.';
      } else if (auto && !auto.this_machine) {
        text += 'Automatic picks ' + auto.label + ' now, through Corveil dispatch.';
      } else if (auto) {
        const waiting = blank && list && Array.isArray(list.machines)
          && list.machines.some((m) => m.skip === 'needs_prompt');
        const passed = list && list.best_unconfirmed;
        // A ticketless session: Automatic doesn't send it elsewhere at all.
        const kept = c.ticketless && list && Array.isArray(list.machines)
          && list.machines.some((m) => m.skip === 'ticketless_unconfirmed');
        text += 'Automatic keeps it on this machine now';
        if (kept) {
          text += ': Crow can’t see whether your other machines can start a ticketless session, so it doesn’t '
            + 'send one there. Pick one by hand to send it there.';
        } else if (passed) {
          // It would have picked that one, but can't tell whether it takes dispatch.
          const who = passed.label || 'another machine';
          text += passed.sampled === false
            ? ': ' + who + ' might rank higher, but it sends no load sample and Corveil doesn’t say whether it '
              + 'takes dispatch. Pick it by hand to send it there.'
            : ': ' + who + ' would rank higher, but Corveil doesn’t say whether it takes dispatch. '
              + 'Pick it by hand to send it there.';
        } else text += waiting ? ': another machine needs a first message.' : '.';
      } else if (list && list.auto_error) {
        text += list.auto_error + '.';
      } else {
        text += 'Automatic picks the least-loaded machine that can take it when you ' + action.toLowerCase() + ' it.';
      }
    } else if (remote(o) && c.ticketless) {
      text += o.label + ' gets it through Corveil dispatch and starts it on a branch of its own. It needs the '
        + 'threads.children trial, the SDK runtime for work sessions, the repo tracked by this workspace '
        + 'and a clone of it in the workspace’s folder there, which Crow can’t see from here.';
      if (o.machine && o.machine.dispatch_confirmed === false) {
        text += ' Corveil doesn’t say whether it takes dispatch: if it’s off there, nothing starts.';
      }
    } else if (remote(o)) {
      text += o.label + ' gets it through Corveil dispatch and names and runs it by its own defaults.';
      if (o.machine && o.machine.dispatch_confirmed === false) {
        text += ' Corveil doesn’t say whether it takes dispatch: if it’s off there, nothing starts.';
      }
    } else if (o && o.reason) {
      text += MACHINE_HERE_NOTES[o.skip] || ('This machine: ' + o.reason + '.');
    }
    if (!isLocal) text += (text ? ' ' : '') + 'Another machine is ' + MACHINE_HOST_LOCAL_ONLY + '.';
    note.textContent = text.trim();
  }

  async function refresh() {
    const ctx = (context && context()) || {};
    const mine = ++seq;
    if (!ctx.workspace) {
      list = null; listError = null; asked = null; answered = null;
      options = optionsFor(null);
      paint();
      return;
    }
    const state = messageState();
    asked = state;
    const params = Object.assign({ workspace: ctx.workspace }, c.listParams || { mode: 'manager' },
      { has_prompt: state !== 'none' });
    if (state !== 'none') params.prompt_bytes = machinePromptBytes(prompt.value.trim());
    if (ctx.agent) params.agent = ctx.agent;
    let res = null;
    let err = null;
    try { res = await rpc('machines-list', params); }
    catch (e) { err = (e && e.message) || String(e); }
    if (mine !== seq) return;  // a later workspace, agent or message asked again
    answered = state;
    list = res;
    // The workspace's gateway can fail on its own (a locked key, a timeout):
    // the list still answers, with this machine alone and the reason in errors.
    const unasked = res && Array.isArray(res.errors)
      ? res.errors.map((e) => e && e.error).filter(Boolean).join('; ') : '';
    listError = err || unasked || null;
    options = optionsFor(res);
    paint();
  }

  // Whether this browser is local changed since the options were worked out
  // (`loadUIConfig` answered after the field was built): work them out again
  // from the listing it has.
  function sync() {
    if (localNow() === isLocal) return;
    options = optionsFor(list);
    paint();
  }

  // ⌘⇧H: the next machine that can take it, round to the start.
  function cycle() {
    const usable = options.filter((o) => !o.disabled);
    if (!usable.length) return;
    const at = usable.findIndex((o) => o.value === select.value);
    select.value = usable[(at + 1) % usable.length].value;
    choose();
    sayNote();
  }

  // Why Create can't go ahead with this host, or null.
  function problem() {
    const o = selected();
    if (!o) return 'Pick a host.';
    if (o.disabled) return unavailable(o);
    if (remote(o) && !prompt.value.trim()) {
      return o.label + ' needs a first message: Corveil sends the ' + noun + ' with one.';
    }
    if (remote(o) && messageState() === 'long') {
      return o.label + ' takes a first message of up to 16 KB: Corveil’s dispatch limit.';
    }
    return null;
  }

  // The `create-manager` params this field adds: the host, and the first
  // message from its own box. A box it was given is its owner's to send.
  function params() {
    const out = { host: select.value };
    const text = prompt.value.trim();
    if (text && ownPrompt) out.prompt = text;
    return out;
  }

  select.onchange = () => { choose(); sayNote(); };
  function onPrompt() {
    // Across blank or 16 KB since the last ask: ask again (not asked at all
    // yet means there is no workspace to ask for).
    if (asked !== null && asked !== messageState()) refresh();
    sayNote();
  }
  if (ownPrompt) prompt.oninput = onPrompt;
  else prompt.addEventListener('input', onPrompt);
  paint();
  return {
    select, note, prompt, refresh, sync, cycle, problem, params,
    // Say why Create waits, and put the cursor where the fix goes.
    showProblem(text) {
      sayNote(text);
      const o = selected();
      (remote(o) && !o.disabled && messageState() !== 'ok' ? prompt : select).focus();
      // A host chosen by hand that can't take it now: ask again, so the next
      // Create goes ahead if it can by then.
      if (o && o.disabled) refresh();
    },
    get options() { return options; },
  };
}

// The toast after a Manager went where the Host said: which machine, and
// whether Automatic chose it, and the warning crowd gave (a machine whose
// dispatch opt-in Corveil doesn't report names the run to check with `crow
// dispatch-status`). Nothing for a Manager you started here yourself. `noun`
// is what went ('Manager' by default; the new-session draft's 'session').
function machinePickToastText(result, noun) {
  const what = noun || 'Manager';
  const host = result && result.host;
  if (!host) return null;
  if (host.this_machine) {
    if (!host.automatic) return null;
    return 'Automatic kept the ' + what + ' on this machine.' + (result.warning ? ' ' + result.warning + '.' : '');
  }
  const where = host.label || host.machine_uid || 'another machine';
  let text = (host.automatic ? 'Automatic picked ' + where : 'Sent to ' + where)
    + ': the ' + what + ' is queued there.';
  if (result.warning) text += ' ' + result.warning + '.';
  return text;
}

// create-manager with a host asks the workspace's gateway first, for its key
// (up to 15 s) and its machines (15 s), before the start's own 60 s. This
// machine picked by hand asks it nothing.
const MACHINE_HOST_CREATE_TIMEOUT_MS = 90000;
function machineHostCreateTimeoutMs(params) {
  const host = params && params.host;
  return host && host !== 'this' && host !== 'local' ? MACHINE_HOST_CREATE_TIMEOUT_MS : undefined;
}

// crowd's code for a call whose outcome is unknown (`DaemonRPCError.outcomeUnknown`):
// Corveil didn't answer the send, so the Manager may be queued anyway.
const MACHINE_OUTCOME_UNKNOWN_CODE = -32010;

// Why Create failed, for the dialog. Giving up waiting, or losing the
// connection to crowd, isn't a failure: the Manager may still start, and a
// second Create would start another.
function machineCreateFailureText(e, params) {
  if (e && e.code === MACHINE_OUTCOME_UNKNOWN_CODE) return e.message + '.';
  if (e && (e.rpcTimeout || e.rpcClosed)) {
    const where = machineHostCreateTimeoutMs(params) ? 'the sidebar here and on your other machines' : 'the sidebar';
    const lost = e.rpcTimeout ? 'Crow stopped waiting for the new Manager'
      : 'The connection to Crow closed before it confirmed the new Manager';
    return lost + ', but it may still start: check ' + where + ' before you create another.';
  }
  return 'New manager failed: ' + ((e && e.message) || e);
}

const MACHINE_PICK_TOAST_MS = 6000;
// Long enough to read a warning and the run id it names.
const MACHINE_PICK_TOAST_WARNING_MS = 20000;
let machinePickToast = null;  // { node, timer }

function dismissMachinePickToast() {
  if (!machinePickToast) return;
  clearTimeout(machinePickToast.timer);
  machinePickToast.node.remove();
  machinePickToast = null;
}

function showMachinePickToast(result, noun) {
  const text = machinePickToastText(result, noun);
  if (!text) return;
  dismissMachinePickToast();
  const node = el('div', 'settle-toast machine-pick-toast');
  node.setAttribute('role', 'status');
  node.appendChild(el('span', 'settle-toast-text machine-pick-toast-text', text));
  node.title = text;
  node.onclick = dismissMachinePickToast;
  document.body.appendChild(node);
  const ms = result.warning ? MACHINE_PICK_TOAST_WARNING_MS : MACHINE_PICK_TOAST_MS;
  machinePickToast = { node, timer: setTimeout(dismissMachinePickToast, ms) };
}
