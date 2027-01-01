const { JSDOM } = require('jsdom');
const vm = require('vm');
const fs = require('fs');
const { loadClientSource, WEB } = require('./load-client');

// Chat view: #/sessions/:id/chat routing, and the transcript renderer
// that turns `get-session-transcript` pages into bubbles + collapsed tool rows.
const epilogue = `
;globalThis.__t = {
  parseRoute, routeToHash,
  newChatState, applyChatPage, ensureChatDom, sendChatMessage, buildChatMarkdown,
  chatSpeakableText, chatSpeechChunks, stopChatSpeech, chatMessageTime,
  chatCompactDisplayText,
  setChatAutoRead, chatAutoReadControl, chatAutoReadQueue,
  get chatAutoRead(){ return chatAutoRead; },
  set chatSpeechUnlocked(v){ chatSpeechUnlocked = v; },
  setChatFollow, chatFollowControl, chatFollowQueue, tryChatFollow, emitEvent, renderHeader, refreshChat,
  get chatFollow(){ return chatFollow; },
  get chatFollowArrival(){ return chatFollowArrival; },
  set chatFollowArrival(v){ chatFollowArrival = v; },
  set chatLastInteractionAt(v){ chatLastInteractionAt = v; },
  get selectedId(){ return selectedId; },
  set sessions(v){ sessions = v; },
  set selectSession(v){ selectSession = v; },
  set selectedBoard(v){ selectedBoard = v; },
  get chatFollowTimer(){ return chatFollowTimer; },
  updateChatMenu, chatMenuKeydown, chatHistoryKeydown, filterChatCommands, formatChatModel, formatChatTokens,
  set chatMd(v){ chatMd = v; },
  set selectedId(v){ selectedId = v; },
  set chatState(v){ chatState = v; },
  get chatState(){ return chatState; },
  selectBoard, showEmptyDetail, clearPageDataOnExpiry,
  applyChatView, setChatViewActive, chatHeaderMeter, chatToggleControl, onChatConfigLoaded,
  insertChatText, chatDrafts, chatDictation,
  chatQuestionDrafts, chatQuestionSending, chatQuestionSent, chatQuestionHold, chatFollowHold,
  set chatViewFlag(v){ uiConfig.chatViewEnabled = v; },
  set rpc(v){ rpc = v; },
  set copyToClipboard(v){ copyToClipboard = v; },
};
`;

const dom = new JSDOM(
  `<!doctype html><html><body>
     <div id="app"></div><div id="sidebar"></div>
     <main id="detail"><header id="detail-header"></header><div id="tabbar"></div>
     <div id="terminal-wrap"></div></main>
     <div id="board"></div>
     <div id="session-switcher" hidden></div>
   </body></html>`,
  { runScripts: 'outside-only', pretendToBeVisual: true, url: 'http://localhost/' }
);
const { window } = dom;
window.WebSocket = function () {
  return { send() {}, close() {},
    set onopen(v) {}, set onmessage(v) {}, set onclose(v) {}, set onerror(v) {} };
};
window.setInterval = () => 0;
window.setTimeout = () => 0;
window.requestAnimationFrame = () => 0;
const realGet = window.document.getElementById.bind(window.document);
window.document.getElementById = (id) => realGet(id)
  || (['chat-view', 'chat-log', 'chat-status', 'chat-send', 'chat-input', 'chat-jump',
    'chat-menu', 'chat-meta', 'chat-cold'].includes(id)
    ? null : window.document.createElement('div'));

const ctx = dom.getInternalVMContext();
// chat.js loads markdown-it lazily via a <script> tag, which jsdom's
// outside-only mode won't execute — evaluate the vendored file directly.
vm.runInContext(fs.readFileSync(WEB + 'markdown-it.min.js', 'utf8'), ctx, { filename: 'markdown-it.min.js' });
try { vm.runInContext(loadClientSource() + epilogue, ctx, { filename: 'app.js' }); }
catch (e) { console.log('[load warn]', e.message); }
const T = ctx.__t;
if (!T) { console.log('FATAL: epilogue did not run'); process.exit(2); }

let failed = 0;
function check(name, ok) {
  if (ok) console.log('  ok  ' + name);
  else { failed++; console.log('  FAIL ' + name); }
}

const SID = 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA';

console.log('chat route');
const r = T.parseRoute('#/sessions/' + SID + '/chat');
check('parses /chat', r && r.view === 'session' && r.sessionId === SID && r.chat === true);
check('round-trips', T.routeToHash(r) === '#/sessions/' + SID + '/chat');
check('chat wins over a terminal id', T.routeToHash({ view: 'session', sessionId: SID, terminalId: 'T', chat: true })
  === '#/sessions/' + SID + '/chat');
check('plain session route unchanged', T.routeToHash({ view: 'session', sessionId: SID }) === '#/sessions/' + SID);

console.log('renderer');
T.chatMd = T.buildChatMarkdown();
check('markdown-it loaded', !!window.markdownit);
T.selectedId = SID;
T.ensureChatDom();
const doc = window.document;
const log = doc.getElementById('chat-log');
const st = T.newChatState(SID);
T.applyChatPage(st, {
  supported: true, reset: true, cursor: 100, path: '/p.jsonl', terminal_id: 'TERM',
  events: [
    { kind: 'user', text: 'Fix it <img src=x onerror=alert(1)>' },
    { kind: 'assistant', text: 'Running **tests** with `swift test`.\n\n```sh\nswift test\n```' },
    { kind: 'tool_call', tool_name: 'Bash', tool_id: 't1', text: 'swift test' },
  ],
});
check('user + assistant bubbles', log.querySelectorAll('.chat-user').length === 1
  && log.querySelectorAll('.chat-assistant').length === 1);
check('no HTML injection', log.querySelector('img') === null
  && log.querySelector('.chat-user').textContent.includes('<img'));
check('inline code + bold', log.querySelector('.chat-assistant code').textContent === 'swift test'
  && log.querySelector('.chat-assistant strong').textContent === 'tests');
check('fenced block renders as code', log.querySelector('.chat-assistant pre code').textContent === 'swift test\n');
const tool = log.querySelector('details.chat-tool');
check('tool call is collapsed', tool && !tool.open && tool.querySelector('.chat-tool-name').textContent === 'Bash');
check('cursor + terminal captured', st.cursor === 100 && st.terminalId === 'TERM' && st.path === '/p.jsonl');
check('mid-turn reads as busy', doc.getElementById('chat-status').classList.contains('busy'));
check('busy shows the pulsing ball (CSS dot without WebGL) + "Working…" (CROW-1548)',
  !!doc.querySelector('#chat-status .chat-working-mark .conn-cover-dot')
  && doc.querySelector('#chat-status .chat-working-label').textContent === 'Working…'
  && !doc.querySelector('#chat-status .action-spinner'));

// Incremental page: the result lands inside the earlier call, not as a new row.
T.applyChatPage(st, {
  supported: true, reset: false, cursor: 200,
  events: [
    { kind: 'tool_result', tool_id: 't1', text: 'FAIL', is_error: true },
    { kind: 'assistant', text: 'Fixed.' },
    { kind: 'turn_end', duration_ms: 65000 },
    { kind: 'turn_end' },
  ],
});
check('result nests in its call', tool.querySelector('.chat-tool-result').textContent === 'FAIL'
  && log.querySelectorAll('details.chat-tool').length === 1);
check('error marks the call', tool.classList.contains('error'));
check('appended, not replaced', log.querySelectorAll('.chat-assistant').length === 2);
check('duplicate turn end collapses', log.querySelectorAll('.chat-turn-end').length === 1);
check('turn duration formatted', log.querySelector('.chat-turn-end').textContent === 'Done · 1m 5s');
check('idle after turn end', !doc.getElementById('chat-status').classList.contains('busy')
  && !doc.querySelector('#chat-status .chat-working-mark'));
check('composer enabled with a terminal', doc.getElementById('chat-send').disabled === false);

// A reset (new transcript file) clears the log.
T.applyChatPage(st, { supported: true, reset: true, truncated: true, cursor: 5, path: '/q.jsonl',
  events: [{ kind: 'user', text: 'hi' }] });
check('reset clears the log', log.querySelectorAll('.chat-msg').length === 1);
check('truncated tail says so', /terminal history/.test(log.querySelector('.chat-notice').textContent));

// Unsupported harness.
const st2 = T.newChatState(SID);
T.applyChatPage(st2, { supported: false, reason: 'Chat view is not supported for cursor yet.', events: [] });
check('unsupported shows the reason', doc.getElementById('chat-status').textContent.includes('cursor'));
check('no terminal → composer disabled', doc.getElementById('chat-send').disabled === true);

console.log('markdown + links');
T.applyChatPage(st, { supported: true, reset: true, cursor: 9, path: '/m.jsonl', events: [
  { kind: 'assistant', text: '## Plan\n\n- one\n- two\n\nSee [the PR](https://github.com/corveil/crow/pull/1) or https://example.com/x.\n\n[bad](javascript:alert(1)) <script>alert(1)</script> ![pic](https://example.com/p.png)' },
  { kind: 'tool_call', tool_name: 'Bash', tool_id: 't9', text: 'gh pr create' },
  { kind: 'tool_result', tool_id: 't9', text: 'Created https://github.com/corveil/crow/pull/2 ok' },
  { kind: 'notice', text: 'Docs: https://example.com/d' },
] });
const mdB = log.querySelector('.chat-assistant');
check('heading + list render', mdB.querySelector('h2') && mdB.querySelectorAll('li').length === 2);
const links = [...mdB.querySelectorAll('a')];
check('markdown link is clickable in a new tab', links.some((a) => a.href === 'https://github.com/corveil/crow/pull/1'
  && a.target === '_blank' && /noopener/.test(a.rel)));
check('bare URL is linkified', links.some((a) => a.href === 'https://example.com/x'));
check('javascript: link is not a link', !links.some((a) => /^javascript:/i.test(a.getAttribute('href') || ''))
  && mdB.textContent.includes('[bad]'));
check('raw HTML stays text', !mdB.querySelector('script') && mdB.textContent.includes('<script>'));
check('image becomes a link, not an <img>', !mdB.querySelector('img') && links.some((a) => a.href === 'https://example.com/p.png'));
const resA = log.querySelector('.chat-tool-result a');
check('URL in tool output is clickable', resA && resA.href === 'https://github.com/corveil/crow/pull/2'
  && log.querySelector('.chat-tool-result').textContent === 'Created https://github.com/corveil/crow/pull/2 ok');
check('URL in a notice is clickable', log.querySelector('.chat-notice a').href === 'https://example.com/d');

console.log('copy as markdown');
const copied = [];
T.copyToClipboard = (t) => copied.push(t);
const SRC = '# Title\n\n- **one**\n- two\n\n```swift\nlet x = 1\nprint(x)\n```\n\nDone.';
T.applyChatPage(st, { supported: true, reset: true, cursor: 3, path: '/c.jsonl', events: [
  { kind: 'assistant', text: SRC },
  { kind: 'user', text: 'Use `rg`' },
] });
const cB = log.querySelector('.chat-assistant');
const msgCopy = cB.querySelector(':scope > .chat-msg-actions > .chat-msg-copy');
check('each bubble has a message Copy', msgCopy && log.querySelector('.chat-user > .chat-msg-actions > .chat-msg-copy'));
// crow#1717: the row comes before the body, so on desktop it floats into the
// bubble's top-right corner (CSS moves it under the text on touch).
check('the chip row is first in the bubble, then the body',
  [cB, log.querySelector('.chat-user')].every((b) => b.firstElementChild.classList.contains('chat-msg-actions')
    && b.children[1].classList.contains('chat-msg-body') && b.children.length === 2));
msgCopy.click();
check('message Copy puts the exact source markdown on the clipboard', copied.pop() === SRC);
check('button reads Copied after a click', msgCopy.classList.contains('copied')
  && msgCopy.getAttribute('aria-label') === 'Copied');
log.querySelector('.chat-user > .chat-msg-actions > .chat-msg-copy').click();
check('user message copies its source too', copied.pop() === 'Use `rg`');
const codeCopy = cB.querySelector('.chat-code-block > .chat-code-copy');
check('fenced block gets its own Copy', codeCopy && cB.querySelectorAll('.chat-code-copy').length === 1);
codeCopy.click();
check('code Copy copies only the block body (no fences, no lang, no trailing newline)',
  copied.pop() === 'let x = 1\nprint(x)');
check('copy controls add no text to the message', !/Copy/.test(cB.textContent)
  && cB.querySelector('.chat-msg-body').textContent === cB.textContent);
check('rendered markdown still lives in the body', cB.querySelector('.chat-msg-body.md h1')
  && cB.querySelector('.chat-msg-body pre code').textContent === 'let x = 1\nprint(x)\n');
cB.dispatchEvent(new window.MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 5, clientY: 5 }));
const ctxItems = [...doc.querySelectorAll('.ctx-menu .ctx-item')];
check('right-click offers Copy as markdown (no Copy without a selection)',
  ctxItems.length === 1 && ctxItems[0].textContent === 'Copy as markdown');
ctxItems[0].click();
check('Copy as markdown copies the source', copied.pop() === SRC && !doc.querySelector('.ctx-menu'));
const h1 = cB.querySelector('h1');
window.getSelection().selectAllChildren(h1);
cB.dispatchEvent(new window.MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 5, clientY: 5 }));
const selItems = [...doc.querySelectorAll('.ctx-menu .ctx-item')];
check('with a selection in the bubble, right-click also offers Copy',
  selItems.map((i) => i.textContent).join(',') === 'Copy,Copy as markdown');
selItems[0].click();
check('Copy copies the selected text', copied.pop() === 'Title');
window.getSelection().removeAllRanges();

// markdown-it failed to load: the fallback renderer gets the same controls.
T.chatMd = null;
T.applyChatPage(st, { supported: true, reset: true, cursor: 4, path: '/f.jsonl', events: [
  { kind: 'assistant', text: 'Run **this**:\n\n```sh\nmake test\n```' },
] });
const fB = log.querySelector('.chat-assistant');
check('fallback renders without markdown-it', !fB.querySelector('.md') && fB.querySelector('pre.chat-code'));
fB.querySelector('.chat-msg-copy').click();
check('fallback message Copy is the source', copied.pop() === 'Run **this**:\n\n```sh\nmake test\n```');
fB.querySelector('.chat-code-copy').click();
check('fallback code Copy is the block body', copied.pop() === 'make test');
T.chatMd = T.buildChatMarkdown();

console.log('pasted content (CROW-1551)');
{
  const BODY = '# not a heading\n\nERROR **boom** at foo_bar_baz *x*\n| a | b |\n<script>window.__pwned = 1</script><img src=x onerror="window.__pwned = 1">';
  const BODY2 = 'second\npaste';
  const SOURCE = 'Why **this**?\n\n<pasted_content id="p1">\n' + BODY + '\n</pasted_content id="p1">\n\nand\n\n<pasted_content id="p2">\n' + BODY2 + '\n</pasted_content id="p2">';
  const TEXT = 'Why **this**?\n\nand';
  T.applyChatPage(st, { supported: true, reset: true, cursor: 6, path: '/paste.jsonl', events: [
    { kind: 'user', text: TEXT, source: SOURCE, pastes: [{ text: BODY, offset: 13 }, { text: BODY2, offset: 18 }] },
  ] });
  const pB = log.querySelector('.chat-user');
  const pBody = pB.querySelector('.chat-msg-body');
  const cards = [...pB.querySelectorAll('details.chat-paste')];
  check('each paste is a collapsed card', cards.length === 2 && cards.every((c) => !c.open));
  check('card summary reads Pasted · N lines with a first-line preview',
    cards[0].querySelector('.chat-tool-name').textContent === 'Pasted · 5 lines'
    && cards[0].querySelector('.chat-tool-input').textContent === '# not a heading'
    && cards[1].querySelector('.chat-tool-name').textContent === 'Pasted · 2 lines');
  const order = [...pBody.children].map((n) => (n.classList.contains('chat-paste') ? 'P' : n.textContent));
  check('prose and pastes keep their order', order.join('|') === 'Why this?|P|and|P');
  check('prose still renders as markdown', pBody.querySelector(':scope > p > strong').textContent === 'this');
  const pre = cards[0].querySelector('pre.chat-paste-body');
  check('paste body is plain text, markdown characters untouched', pre && pre.textContent === BODY
    && !cards[0].querySelector('h1, strong, em, table, code'));
  check('paste body HTML stays inert', !log.querySelector('script') && !log.querySelector('img')
    && window.__pwned === undefined && pre.textContent.includes('<img src=x onerror='));
  check('no paste tag text anywhere in the bubble', !pB.textContent.includes('pasted_content'));
  check('a paste card gets one Copy, not a code-block Copy too',
    cards[0].querySelectorAll('.chat-code-copy').length === 1 && pBody.querySelectorAll('.chat-code-copy').length === 2);
  cards[0].querySelector('.chat-code-copy').click();
  check('card Copy copies just the paste body', copied.pop() === BODY);
  pB.querySelector(':scope > .chat-msg-actions > .chat-msg-copy').click();
  check('message Copy returns the source, tags included', copied.pop() === SOURCE);
  pB.dispatchEvent(new window.MouseEvent('contextmenu', { bubbles: true, cancelable: true, clientX: 5, clientY: 5 }));
  const pItems = [...doc.querySelectorAll('.ctx-menu .ctx-item')];
  pItems[pItems.length - 1].click();
  check('Copy as markdown returns the source too', copied.pop() === SOURCE);
  const spoken = T.chatSpeakableText(pBody).join(' ');
  check('Listen reads the card label, not the paste body',
    spoken === 'Why this? Pasted text, 5 lines. and Pasted text, 2 lines.' && !spoken.includes('boom'));
  check('history recalls the prose and the pasted text, no tags',
    st.history[st.history.length - 1] === 'Why **this**?\n\n' + BODY + '\n\nand\n\n' + BODY2);

  // A paste-only message (Crow's own auto-respond prompt arrives like this).
  T.applyChatPage(st, { supported: true, reset: true, cursor: 7, path: '/paste.jsonl', events: [
    { kind: 'user', text: '', source: '<pasted_content id="a">\none\n</pasted_content id="a">',
      pastes: [{ text: 'one', offset: 0 }] },
    { kind: 'user', text: 'no pastes here **bold**' },
  ] });
  const [only, plainB] = log.querySelectorAll('.chat-user');
  check('a paste-only message is one card and still has a Copy', only.querySelectorAll('.chat-paste').length === 1
    && !only.querySelector('p') && only.querySelector('.chat-tool-name').textContent === 'Pasted · 1 line'
    && only.querySelector(':scope > .chat-msg-actions > .chat-msg-copy'));
  check('a message without pastes renders as before', !plainB.querySelector('.chat-paste')
    && plainB.querySelector('strong').textContent === 'bold');

  // Fallback renderer (markdown-it failed to load) gets the same cards.
  T.chatMd = null;
  T.applyChatPage(st, { supported: true, reset: true, cursor: 8, path: '/paste.jsonl', events: [
    { kind: 'user', text: 'see', source: 'x', pastes: [{ text: '**raw**', offset: 3 }] },
  ] });
  const fbB = log.querySelector('.chat-user');
  check('fallback: card body stays raw', fbB.querySelector('.chat-paste-body').textContent === '**raw**'
    && fbB.querySelector('.chat-msg-body > p').textContent === 'see');
  T.chatMd = T.buildChatMarkdown();
}

console.log('compaction summary (CROW-1576)');
{
  // Synthetic summary in the shape Claude Code records: markdown, a
  // multi-line system-reminder and a one-line one mid-text, the artifact marker.
  const SUMMARY = '<artifact-content-authored-by-others/>\nArtifacts below were written by others.\n\n'
    + 'This session is being continued from a previous conversation.\n\n## Primary Request\n- Fix **the widget**\n\n'
    + '<system-reminder>\nSECRET-REMINDER line one\nline two\n</system-reminder>\n\n'
    + '```\nmake test\n```\n<system-reminder>SECOND-REMINDER</system-reminder>\n## Next Step\nRun <b>it</b>.';
  const historyBefore = st.history.slice();
  T.applyChatPage(st, { supported: true, reset: true, cursor: 20, path: '/compact.jsonl', events: [
    { kind: 'user', text: 'before' },
    { kind: 'notice', text: 'Conversation compacted', ts: '2026-12-02T10:00:00Z', compact_id: 'b1', compact_summary: SUMMARY },
    { kind: 'notice', text: 'Conversation compacted', compact_id: 'b2' },
  ] });
  const cards = [...log.querySelectorAll('details.chat-compact')];
  check('a compaction with a summary is one collapsed card', cards.length === 1 && !cards[0].open);
  const card = cards[0];
  check('no user bubble holds the summary', log.querySelectorAll('.chat-user').length === 1
    && !log.querySelector('.chat-user').textContent.includes('being continued'));
  check('the card is not a plain notice row too', [...log.querySelectorAll('.chat-notice')].length === 1);
  const label = card.querySelector('summary .chat-tool-name').textContent;
  const lines = T.chatCompactDisplayText(SUMMARY).split('\n').length;
  check('card reads Conversation compacted · Summary · N lines',
    label === 'Conversation compacted · Summary · ' + lines + ' lines');
  const body = card.querySelector('.chat-compact-body');
  // The bubble's DOM shape, so the `.chat-msg .md …` stylesheet applies.
  check('the markdown root is a .md child of .chat-msg, as in a bubble',
    body.classList.contains('chat-msg') && !body.classList.contains('md')
    && body.querySelector(':scope > .chat-msg-body.md') && card.querySelector('.chat-msg .md h2')
    && card.querySelector('.chat-msg .md .chat-code-block > pre'));
  check('expanded body is the summary as markdown', body.querySelector('h2')
    && body.querySelector('h2').textContent === 'Primary Request'
    && body.querySelector('li strong').textContent === 'the widget');
  check('no reminder or artifact tag text, collapsed or expanded',
    !card.textContent.includes('system-reminder') && !card.textContent.includes('REMINDER')
    && !card.textContent.includes('artifact-content-authored-by-others'));
  check('summary HTML stays inert', !card.querySelector('b') && body.textContent.includes('<b>it</b>'));
  check('a code block in the summary keeps its own Copy', body.querySelectorAll('.chat-code-copy').length === 1);
  const own = card.querySelector('.chat-compact-block > .chat-code-copy');
  own.click();
  check('card Copy copies the summary exactly as recorded', copied.pop() === SUMMARY);
  check('the summary never reaches composer history',
    st.history.length === historyBefore.length + 1 && st.history[st.history.length - 1] === 'before'
    && !st.history.some((h) => h.includes('being continued')));
  check('Listen reads the label only', card.dataset.speech === 'Conversation compacted.');
  const plain = log.querySelector('.chat-notice');
  check('a notice without a summary renders as before', plain.textContent === 'Conversation compacted'
    && !plain.querySelector('details') && plain.dataset.compactId === 'b2');

  // The live tail read the boundary before its summary was written: the next
  // page's card replaces that plain notice, and only that one.
  T.applyChatPage(st, { supported: true, cursor: 21, path: '/compact.jsonl', events: [
    { kind: 'user', text: 'after' },
    { kind: 'notice', text: 'Conversation compacted', compact_id: 'b2', compact_summary: 'Short summary.' },
  ] });
  check('a summary from a later page replaces its own boundary notice',
    log.querySelectorAll('details.chat-compact').length === 2 && !log.querySelector('.chat-notice'));
  const order = [...log.children].map((n) => n.classList.contains('chat-compact') ? 'C' : n.classList.contains('chat-user') ? 'U' : '?');
  check('the joined card keeps the boundary position', order.join('') === 'UCCU');
  check('one-line summary says 1 line', log.querySelectorAll('details.chat-compact')[1]
    .querySelector('.chat-tool-name').textContent === 'Conversation compacted · Summary · 1 line');

  // A summary for a different compaction never swallows another notice.
  T.applyChatPage(st, { supported: true, reset: true, cursor: 22, path: '/compact.jsonl', events: [
    { kind: 'notice', text: 'Conversation compacted', compact_id: 'old' },
    { kind: 'notice', text: 'Build done' },
    { kind: 'notice', text: 'Conversation compacted', compact_id: 'new', compact_summary: 'x' },
  ] });
  check('a stray notice is not swallowed', log.querySelectorAll('.chat-notice').length === 2
    && log.querySelectorAll('details.chat-compact').length === 1);

  // Fallback renderer (markdown-it failed to load): still a card, tags still stripped.
  T.chatMd = null;
  T.applyChatPage(st, { supported: true, reset: true, cursor: 23, path: '/compact.jsonl', events: [
    { kind: 'notice', text: 'Conversation compacted', compact_summary: SUMMARY },
  ] });
  const fb = log.querySelector('details.chat-compact');
  check('fallback: card with tags stripped', fb && !fb.textContent.includes('system-reminder')
    && fb.querySelector('.chat-compact-body pre').textContent === 'make test');
  T.chatMd = T.buildChatMarkdown();
}

console.log('timestamps (#1537)');
{
  // "now" is injected and every ts is built from local-time fields, so the
  // checks hold in any timezone and at any time of day.
  const at = (y, mo, d, h, mi) => new Date(y, mo, d, h, mi);
  const NOW = at(2026, 10, 26, 18, 0);
  const hm = (d) => d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  // With the year when `d` isn't in `n`'s: three days ago is last year on Jan 1-3.
  const md = (d, n = NOW) => d.toLocaleDateString(undefined, { month: 'short', day: 'numeric',
    ...(d.getFullYear() !== n.getFullYear() && { year: 'numeric' }) });
  const sameDay = at(2026, 10, 26, 0, 5);
  const t1 = T.chatMessageTime(sameDay.toISOString(), NOW);
  check('today: time only', t1 && t1.date === '' && t1.time === hm(sameDay) && t1.label === hm(sameDay));
  check('today: an ISO datetime and a full tooltip', t1.iso === sameDay.toISOString()
    && t1.full.includes('2026') && t1.full.length > t1.label.length);
  const yesterday = at(2026, 10, 25, 23, 59);
  const t2 = T.chatMessageTime(yesterday.toISOString(), NOW);
  check('an older day: date and time', t2.date === md(yesterday) && t2.label === md(yesterday) + ', ' + hm(yesterday));
  const lastYear = at(2025, 10, 26, 18, 0);
  const t3 = T.chatMessageTime(lastYear.toISOString(), NOW);
  check('an older year: the date carries the year', /2025/.test(t3.date) && !/2026/.test(t3.date));
  check('missing / empty / unparsable ts → null', T.chatMessageTime(undefined, NOW) === null
    && T.chatMessageTime('', NOW) === null && T.chatMessageTime('not a date', NOW) === null);
  // crow#1738: a clock that never got a time reads the epoch. No time beats a wrong one.
  check('the Unix epoch (or before) → null', T.chatMessageTime('1970-01-01T00:00:00.000Z', NOW) === null
    && T.chatMessageTime(new Date(0).toISOString(), NOW) === null && T.chatMessageTime('1969-12-31T23:00:00Z', NOW) === null);

  const now = new Date();
  const old = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 3, 15, 42);
  const TSRC = 'Reply **here**.';
  T.applyChatPage(st, { supported: true, reset: true, cursor: 6, path: '/t.jsonl', events: [
    { kind: 'user', text: 'old one', ts: old.toISOString() },
    { kind: 'assistant', text: TSRC, ts: now.toISOString() },
    { kind: 'turn_end', duration_ms: 62000, ts: now.toISOString() },
    { kind: 'user', text: 'no time' },
    { kind: 'assistant', text: 'bad time', ts: 'garbage' },
    { kind: 'turn_end', duration_ms: 1000, ts: 'garbage' },
  ] });
  const [tU, tU2] = [...log.querySelectorAll('.chat-user')];
  const [tA, tA2] = [...log.querySelectorAll('.chat-assistant')];
  const aTime = tA.querySelector(':scope > .chat-msg-actions > time.chat-msg-time');
  check('assistant bubble: time first in the chip column', aTime
    && tA.querySelector('.chat-msg-actions').firstElementChild === aTime);
  check('today: data-time only, no data-date', aTime.dataset.time === hm(now) && !('date' in aTime.dataset));
  check('datetime + title carry the full time', aTime.getAttribute('datetime') === now.toISOString()
    && aTime.title === T.chatMessageTime(now.toISOString()).full);
  const uTime = tU.querySelector('.chat-msg-actions > .chat-msg-time');
  check('user bubble: an older day shows its date too', uTime && uTime.dataset.date === md(old, now)
    && uTime.dataset.time === hm(old));
  check('the time adds no text to the bubble (selection / textContent stay clean)',
    !aTime.textContent && tA.textContent === tA.querySelector('.chat-msg-body').textContent);
  check('Listen text never includes the time',
    !T.chatSpeakableText(tA.querySelector('.chat-msg-body')).join(' ').includes(hm(now)));
  copied.length = 0;
  tA.querySelector('.chat-msg-copy').click();
  check('Copy is still only the source markdown', copied.pop() === TSRC);
  aTime.click();
  check('a tap toggles the full date (phone)', aTime.classList.contains('full'));
  aTime.click();
  check('a second tap toggles it back', !aTime.classList.contains('full'));
  const ends = [...log.querySelectorAll('.chat-turn-end')];
  check('turn end shows when it ended', ends[0].textContent === 'Done · 1m 2s · ' + hm(now)
    && ends[0].title === T.chatMessageTime(now.toISOString()).full);
  check('no ts: bubbles render as before', !tU2.querySelector('.chat-msg-time')
    && tU2.querySelector('.chat-msg-actions').children.length === 1);
  check('unparsable ts: no time, no "Invalid Date"', !tA2.querySelector('.chat-msg-time')
    && !/Invalid/.test(log.innerHTML));
  check('unparsable ts: turn end as before', ends[1].textContent === 'Done · 1s' && !ends[1].title);
  // The Listen checks below start from the log as it stands: leave it time-free.
  T.applyChatPage(st, { supported: true, reset: true, cursor: 7, path: '/u.jsonl', events: [
    { kind: 'assistant', text: 'Plain.' } ] });
}

console.log('listen');
check('no Listen when speechSynthesis is missing (jsdom has none)', !log.querySelector('.chat-msg-listen'));
check('bubbles have no Select chip (#1509)', !log.querySelector('.chat-msg-select')
  && [...log.querySelectorAll('.chat-msg-actions')].every((a) => a.children.length === 1));
// A fake speechSynthesis with a real queue: cancel() errors every queued
// utterance ('canceled'), endAll() plays the queue to the end.
const synth = {
  queue: [], spoken: [], cancels: 0, paused: false,
  speak(u) { this.queue.push(u); this.spoken.push(u.text); },
  cancel() { this.cancels++; for (const u of this.queue.splice(0)) if (u.onerror) u.onerror({ error: 'canceled' }); },
  resume() { this.paused = false; },
  endAll() { for (const u of this.queue.splice(0)) if (u.onend) u.onend({}); },
};
window.speechSynthesis = synth;
window.SpeechSynthesisUtterance = function (text) { this.text = text; };
const LSRC = '# Plan\n\nRun **this** now with `rg`.\n\n```sh\nmake test\n```\n\n'
  + 'See https://github.com/corveil/crow/pull/2 for details.\n\n| a | b |\n|---|---|\n| 1 | 2 |';
T.applyChatPage(st, { supported: true, reset: true, cursor: 5, path: '/l.jsonl', events: [
  { kind: 'assistant', text: LSRC },
  { kind: 'user', text: 'and you?' },
  { kind: 'assistant', text: 'Second reply.' },
] });
const [lA, lB] = [...log.querySelectorAll('.chat-assistant')];
const listenA = lA.querySelector('.chat-msg-actions > .chat-msg-listen');
const listenB = lB.querySelector('.chat-msg-listen');
check('every assistant bubble gets Listen', listenA && listenB);
check('user bubbles get no Listen', !log.querySelector('.chat-user .chat-msg-listen'));
check('Listen adds no text to the message (selection / Copy stay clean)',
  lA.querySelector('.chat-msg-body').textContent === lA.textContent && !/Listen/.test(lA.textContent));
check('assistant bubbles carry only Copy and Listen (no Select, #1509)',
  [...lA.querySelector('.chat-msg-actions').children].map((c) => c.className).join('|')
    === 'chat-chip chat-copy chat-msg-copy|chat-chip chat-msg-listen');
listenA.click();
check('Listen speaks the rendered text: no markdown, code block replaced, URL read as host',
  JSON.stringify(synth.spoken) === JSON.stringify(
    ['Plan', 'Run this now with rg.', 'Code block.', 'See link to github.com for details.', 'a, b', '1, 2']));
check('code-block contents are never spoken', !synth.spoken.some((t) => /make test/.test(t)));
check('the button reads Stop while speaking', listenA.classList.contains('speaking')
  && listenA.getAttribute('aria-pressed') === 'true' && listenA.getAttribute('aria-label') === 'Stop reading');
listenA.click();
check('tapping again stops it', synth.cancels === 1 && synth.queue.length === 0
  && !listenA.classList.contains('speaking') && listenA.getAttribute('aria-pressed') === 'false');
synth.spoken.length = 0;
listenA.click();
listenB.click();
check('starting a second bubble stops the first (one utterance stream at a time)',
  synth.cancels === 2 && !listenA.classList.contains('speaking') && listenB.classList.contains('speaking')
  && synth.queue.length === 1 && synth.queue[0].text === 'Second reply.');
synth.endAll();
check('the last chunk ending resets the button, with no extra cancel',
  !listenB.classList.contains('speaking') && synth.cancels === 2);
T.stopChatSpeech();
check('stopping when nothing plays cancels nothing (spares notification lines)', synth.cancels === 2);
listenA.click();
{ const u = synth.queue.shift(); if (u.onend) u.onend({}); } // a middle chunk finishing is not the end
check('a middle chunk ending keeps playing', listenA.classList.contains('speaking'));
let c0 = synth.cancels;
synth.cancel(); // someone else cancelled (a notification Preview, which then speaks its line)
check('a cancel from elsewhere resets the button without cancelling again (the Preview line survives)',
  !listenA.classList.contains('speaking') && synth.cancels === c0 + 1);
listenA.click();
c0 = synth.cancels;
synth.queue[1].onerror({ error: 'synthesis-failed' });
check('a chunk that fails to synthesize stops the rest of the reply', !listenA.classList.contains('speaking')
  && synth.cancels === c0 + 1 && synth.queue.length === 0);

const sentence = 'This is sentence number %d of a long reply, and it has a few words in it. ';
const longPara = Array.from({ length: 30 }, (_, i) => sentence.replace('%d', i + 1)).join('').trim();
const chunks = T.chatSpeechChunks([longPara, 'Short.']);
check('a long paragraph is split into chunks of at most 200 characters',
  chunks.length > 5 && chunks.every((c) => c.length <= 200));
check('…packed by sentence, losing nothing', chunks.slice(0, -1).join(' ') === longPara
  && chunks.every((c, i) => i === chunks.length - 1 || /\.$/.test(c)) && chunks[chunks.length - 1] === 'Short.');
const runOn = Array.from({ length: 120 }, () => 'word').join(' ');
const runChunks = T.chatSpeechChunks([runOn]);
check('a run-on sentence is cut at spaces', runChunks.length === 3
  && runChunks.every((c) => c.length <= 200 && !/^ | $/.test(c)) && runChunks.join(' ') === runOn);
listenA.click();
check('a long reply queues every chunk at once (inside the tap, for iOS)', synth.queue.length === 6);
T.stopChatSpeech();

delete window.speechSynthesis;
T.applyChatPage(st, { supported: true, reset: true, cursor: 6, path: '/u.jsonl', events: [
  { kind: 'assistant', text: 'No voice here.' },
] });
check('Listen is hidden once speechSynthesis is gone', !log.querySelector('.chat-msg-listen'));
window.speechSynthesis = synth;

console.log('sending');
const calls = [];
T.rpc = async (m, p) => { calls.push([m, p]); return {}; };
const st3 = T.newChatState(SID);
T.chatState = st3;
T.applyChatPage(st3, { supported: true, reset: true, cursor: 1, path: '/d.jsonl', terminal_id: 'TERM', events: [] });
// [id=…], not #id: jsdom answers #id through the stubbed getElementById above,
// which hands back a stand-in div for any unknown id.
check('no driver UI is rendered', !doc.querySelector('[id="chat-driver"]') && !doc.querySelector('.chat-permission'));
(async () => {
  calls.length = 0;
  doc.getElementById('chat-input').value = 'hello';
  await T.sendChatMessage();
  await new Promise((r) => setImmediate(r));
  const sends = calls.filter(([m]) => m === 'send' || m.startsWith('chat-driver'));
  check('composer types into the agent terminal via send (Enter appended)', sends.length === 1
    && sends[0][0] === 'send' && sends[0][1].terminal_id === 'TERM' && sends[0][1].text === 'hello\n');

  console.log('slash menu');
  const COMMANDS = [
    { name: 'clear', description: 'Start a new conversation', kind: 'builtin', scope: 'builtin' },
    { name: 'compact', description: 'Summarize the conversation', kind: 'builtin', scope: 'builtin' },
    { name: 'review-pr', description: 'Review a pull request', kind: 'skill', scope: 'project' },
    { name: 'ship', description: 'Compact and ship it', kind: 'command', scope: 'user' },
  ];
  let listCalls = 0;
  T.rpc = async (m) => {
    if (m === 'list-chat-commands') { listCalls++; return { supported: true, commands: COMMANDS }; }
    return {};
  };
  const st4 = T.newChatState(SID);
  T.chatState = st4;
  T.applyChatPage(st4, { supported: true, reset: true, cursor: 1, path: '/s.jsonl', terminal_id: 'TERM',
    agent_kind: 'claude-code', events: [] });
  const input = doc.getElementById('chat-input');
  const menu = doc.getElementById('chat-menu');
  const key = (k) => {
    const e = new window.KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true });
    return T.chatMenuKeydown(e);
  };
  input.value = 'hello /review'; T.updateChatMenu();
  check('no menu unless / leads the message', menu.hidden);
  input.value = '/'; input.setSelectionRange(1, 1); T.updateChatMenu();
  await new Promise((r) => setImmediate(r));
  check('commands fetched once, on the first /', listCalls === 1);
  check('menu lists every command for a bare /', !menu.hidden && menu.querySelectorAll('.chat-menu-item').length === 4);
  input.value = '/comp'; input.setSelectionRange(5, 5); T.updateChatMenu();
  const names = () => [...menu.querySelectorAll('.chat-menu-name')].map((n) => n.textContent);
  check('prefix matches rank before description matches', names().join(',') === '/compact,/ship');
  check('ArrowDown moves the selection', key('ArrowDown') && menu.querySelector('.active .chat-menu-name').textContent === '/ship');
  check('ArrowDown wraps', key('ArrowDown') && menu.querySelector('.active .chat-menu-name').textContent === '/compact');
  check('Enter picks the item', key('Enter') && input.value === '/compact ' && menu.hidden);
  input.value = '/rev extra words'; input.setSelectionRange(4, 4); T.updateChatMenu();
  check('Tab picks and keeps the arguments', key('Tab') && input.value === '/review-pr extra words');
  input.value = '/cl'; input.setSelectionRange(3, 3); T.updateChatMenu();
  check('Escape closes without picking', key('Escape') && menu.hidden && input.value === '/cl');
  check('keys pass through when the menu is closed', key('Enter') === false);
  input.value = '/r'; input.setSelectionRange(2, 2); T.updateChatMenu();
  menu.querySelector('.chat-menu-item').dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
  check('tapping an item picks it', input.value === '/review-pr ');
  check('filter ignores case', T.filterChatCommands(COMMANDS, 'REV').length === 1);
  const st5 = T.newChatState(SID);
  T.chatState = st5;
  T.applyChatPage(st5, { supported: true, reset: true, cursor: 1, path: '/c.jsonl', terminal_id: 'TERM',
    agent_kind: 'codex', events: [] });
  input.value = '/'; input.setSelectionRange(1, 1); T.updateChatMenu();
  check('no menu for non-Claude sessions', menu.hidden && listCalls === 1);

  // A daemon without the RPC: one request, a message, and no retry loop.
  let failCalls = 0;
  T.rpc = async (m) => { if (m === 'list-chat-commands') { failCalls++; throw new Error('Unknown method'); } return {}; };
  const st7 = T.newChatState(SID);
  T.chatState = st7;
  T.applyChatPage(st7, { supported: true, reset: true, cursor: 1, path: '/f.jsonl', terminal_id: 'TERM',
    agent_kind: 'claude-code', events: [] });
  input.value = '/'; input.setSelectionRange(1, 1); T.updateChatMenu();
  for (let i = 0; i < 5; i++) await new Promise((r) => setImmediate(r));
  T.updateChatMenu();
  check('a failed command fetch is not retried in a loop', failCalls === 1);
  check('…and says commands are unavailable', !menu.hidden && menu.textContent.includes('unavailable'));

  console.log('focus on session switch');
  const pending = () => new Promise(() => {}); // RPCs never answer; pages are applied by hand
  T.rpc = pending;
  T.setChatViewActive(true);
  input.blur();
  const pageFor = (sid) => ({ supported: true, reset: true, cursor: 1, path: '/' + sid, terminal_id: 'TERM-' + sid,
    agent_kind: 'claude-code', events: [] });
  T.selectedId = 'S-A';
  T.applyChatView();
  check('no focus while the composer is still disabled', doc.activeElement !== input);
  T.applyChatPage(T.chatState, pageFor('S-A'));
  check('focuses the composer once it is enabled', doc.activeElement === input);
  input.blur();
  T.applyChatPage(T.chatState, { supported: true, reset: false, cursor: 2, events: [] });
  check('a later poll does not grab focus back', doc.activeElement !== input);

  const other = doc.createElement('input');
  doc.body.appendChild(other);
  T.selectedId = 'S-B';
  T.applyChatView();
  other.focus();
  T.applyChatPage(T.chatState, pageFor('S-B'));
  check('another focused text field keeps focus', doc.activeElement === other);
  other.remove();

  window.matchMedia = (q) => ({ matches: /coarse/.test(q) });
  T.selectedId = 'S-C';
  T.applyChatView();
  T.applyChatPage(T.chatState, pageFor('S-C'));
  check('no auto-focus on touch devices (no surprise keyboard)', doc.activeElement !== input);
  delete window.matchMedia;

  console.log('prompt history');
  T.rpc = pending;
  T.selectedId = 'H-1';
  T.applyChatView();
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/h', terminal_id: 'T-H',
    agent_kind: 'claude-code', events: [
      { kind: 'user', text: 'first' }, { kind: 'assistant', text: 'a' },
      { kind: 'user', text: 'second' }, { kind: 'user', text: 'second' },
      { kind: 'user', text: 'line one\nline two' },
    ] });
  const hk = (k, mods) => T.chatHistoryKeydown(new window.KeyboardEvent('keydown',
    Object.assign({ key: k, bubbles: true, cancelable: true }, mods || {})), input);
  input.value = '';
  check('↑ on an empty composer recalls the newest prompt', hk('ArrowUp') && input.value === 'line one\nline two');
  input.setSelectionRange(input.value.length, input.value.length);
  check('↑ with the caret below line one moves the caret, not history', hk('ArrowUp') === false);
  input.setSelectionRange(0, 0);
  check('↑ from the first line steps back (repeats collapsed)', hk('ArrowUp') && input.value === 'second');
  check('↑ again', hk('ArrowUp') && input.value === 'first');
  check('↑ at the oldest stays put', hk('ArrowUp') && input.value === 'first');
  check('↓ steps forward', hk('ArrowDown') && input.value === 'second');
  hk('ArrowDown');
  input.setSelectionRange(input.value.length, input.value.length);
  check('↓ past the newest clears the composer', hk('ArrowDown') && input.value === '');
  input.value = 'my draft';
  check('a draft is never overwritten by ↑', hk('ArrowUp') === false && input.value === 'my draft');
  input.value = '';
  check('modified arrows are left alone', hk('ArrowUp', { shiftKey: true }) === false);
  hk('ArrowUp');
  input.value = input.value + ' edited';
  check('an edited recall counts as a draft', hk('ArrowDown') === false && hk('ArrowUp') === false);

  console.log('per-session drafts');
  T.selectedId = 'D-A';
  T.applyChatView();
  input.value = 'half-typed for A';
  T.selectedId = 'D-B';
  T.applyChatView();
  check('switching sessions does not carry the draft over', input.value === '');
  input.value = 'for B';
  T.selectedId = 'D-A';
  T.applyChatView();
  check('switching back restores that session\'s draft', input.value === 'half-typed for A');
  T.selectedId = 'D-B';
  T.applyChatView();
  check('and the other one', input.value === 'for B');
  input.value = '';

  console.log('context meter (header Agent row)');
  const st6 = T.newChatState(SID);
  T.chatState = st6;
  const agentRow = doc.createElement('div');
  agentRow.className = 'meta';
  agentRow.textContent = 'Agent: Claude Code';
  let handoffOpened = false;
  agentRow.onclick = () => { handoffOpened = true; };
  agentRow.appendChild(T.chatHeaderMeter(SID));
  doc.body.appendChild(agentRow);
  const meta = doc.getElementById('chat-header-meter');
  check('meter slot sits in the Agent row', meta && meta.parentNode === agentRow);
  T.applyChatPage(st6, { supported: true, reset: true, cursor: 1, path: '/u.jsonl', terminal_id: 'TERM',
    agent_kind: 'claude-code', events: [] });
  check('meter hidden until usage arrives', meta.hidden);
  T.applyChatPage(st6, { supported: true, reset: false, cursor: 2, events: [],
    usage: { used_tokens: 84000, max_tokens: 1000000, model: 'claude-opus-5-5', max_source: 'model_table' } });
  check('meter shows model + percent', !meta.hidden && meta.querySelector('.chat-meta-model').textContent === 'Opus 5.5'
    && meta.querySelector('.chat-meter-pct').textContent === '8.4%');
  check('detail has used / max', meta.querySelector('.chat-meter-detail').textContent === '84k / 1M tokens');
  T.applyChatPage(st6, { supported: true, reset: false, cursor: 3, events: [{ kind: 'user', text: 'x' }] });
  check('a page without usage keeps the last value', meta.querySelector('.chat-meter-pct').textContent === '8.4%');
  T.applyChatPage(st6, { supported: true, reset: false, cursor: 4, events: [],
    usage: { used_tokens: 190000, max_tokens: 200000, model: 'claude-sonnet-4-5' } });
  check('red above 90%', meta.querySelector('.chat-meter').classList.contains('over'));
  check('detail shows used / max', meta.querySelector('.chat-meter-detail').textContent === '190k / 200k tokens');
  T.applyChatPage(st6, { supported: true, reset: false, cursor: 5, events: [],
    usage: { used_tokens: 51234, max_tokens: null, model: 'mystery-model' } });
  check('unknown window → token count, no percent', !meta.querySelector('.chat-meter-ring')
    && meta.querySelector('.chat-meter-pct').textContent === '51k tokens');
  meta.querySelector('.chat-meter').click();
  check('clicking the meter does not open the handoff menu', handoffOpened === false);
  T.applyChatPage(st6, { supported: true, reset: false, cursor: 6, events: [] });
  check('a tapped-open detail survives the next poll', meta.querySelector('.chat-meter').classList.contains('open'));
  meta.querySelector('.chat-meter').click();
  check('tapping again closes it', !meta.querySelector('.chat-meter').classList.contains('open'));
  // A header rebuilt for another session, or in terminal mode, shows no meter.
  const otherSlot = T.chatHeaderMeter('OTHER-SESSION');
  check('no meter for a session other than the chat one', otherSlot.hidden && !otherSlot.textContent);
  T.setChatViewActive(false);
  const term = T.chatHeaderMeter(SID);
  check('no meter in terminal mode', term.hidden && !term.textContent);
  T.setChatViewActive(true);
  const rebuilt = T.chatHeaderMeter(SID);
  check('a rebuilt header refills the meter from chat state', !rebuilt.hidden && rebuilt.textContent.includes('tokens'));
  check('model names', T.formatChatModel('claude-haiku-5-5') === 'Haiku 5.5' && T.formatChatModel('gpt-5.5') === 'gpt-5.5');
  check('token formatting', T.formatChatTokens(999) === '999' && T.formatChatTokens(1500) === '1.5k' && T.formatChatTokens(1000000) === '1M');

  console.log('cold-cache notice (CROW-1499)');
  {
    const cold = doc.querySelector('[id="chat-cold"]');
    const composer = doc.querySelector('[id="chat-composer"]');
    check('notice sits right above the composer', cold && cold.nextElementSibling === composer);
    // As the browser gets it: no `idle_seconds`, which crowd leaves out of a
    // digested `list-sessions` (RPCReplyDigest.swift).
    const lastRequest = new Date(Date.now() - (3 * 3600 + 130) * 1000).toISOString();
    const ctxOf = (over) => Object.assign({ tokens: 704312, max_tokens: 1000000, large: true,
      cache_expired: true, cache_ttl_seconds: 3600, last_request_at: lastRequest }, over);
    const stc = T.newChatState('COLD-1');
    T.chatState = stc;
    const page = (n) => T.applyChatPage(stc, { supported: true, reset: n === 1, cursor: n, path: '/c.jsonl',
      terminal_id: 'TERM', events: [] });
    T.sessions = [{ id: 'COLD-1', context: ctxOf({}) }];
    page(1);
    check('large + expired shows the notice with the token count', !cold.hidden
      && cold.textContent === 'Prompt cache expired (idle 3h 2m): the next message re-writes all 704k tokens of context.');
    check('it does not block Send', doc.getElementById('chat-send').disabled === false);
    T.sessions = [{ id: 'COLD-1', context: ctxOf({ cache_expired: false }) }];
    page(2);
    check('a warm cache hides it', cold.hidden && cold.textContent === '');
    T.sessions = [{ id: 'COLD-1', context: ctxOf({ large: false, tokens: 42000 }) }];
    page(3);
    check('a small session never shows it', cold.hidden);
    T.sessions = [{ id: 'COLD-1', context: ctxOf({ cache_expired: null }) }];
    page(4);
    check('an unknown cache state shows nothing', cold.hidden);
    T.sessions = [{ id: 'COLD-1', context: null }];
    page(5);
    check('no context shows nothing', cold.hidden);
    T.sessions = [{ id: 'OTHER', context: ctxOf({}) }];
    page(6);
    check('another session\'s context is not this one\'s', cold.hidden);
    // A send pays the rebuild; the notice stays quiet until a newer call lands.
    T.sessions = [{ id: 'COLD-1', context: ctxOf({}) }];
    page(7);
    calls.length = 0;
    T.rpc = async (m, p) => { calls.push([m, p]); return {}; };
    doc.getElementById('chat-input').value = 'go';
    await T.sendChatMessage();
    check('the send goes through as one action', calls.some(([m, p]) => m === 'send' && p.text === 'go\n'));
    check('after sending, the notice hides', cold.hidden);
    page(8);
    check('…and stays hidden while the session list lags', cold.hidden);
    T.sessions = [{ id: 'COLD-1', context: ctxOf({ last_request_at: '2026-11-25T15:00:00Z' }) }];
    page(9);
    check('a later expiry warns again', !cold.hidden);
    const sdkSt = T.newChatState('COLD-1', true);
    T.chatState = sdkSt;
    T.applyChatPage(sdkSt, { supported: true, reset: true, cursor: 1, events: [] });
    check('not for the SDK spike', cold.hidden);
    T.sessions = [];
    T.rpc = pending;
  }

  console.log('file drop into the composer (#1390)');
  const uploads = [];
  window.fetch = async (url, opts) => {
    uploads.push({ url, name: decodeURIComponent(opts.headers['X-Filename']), type: opts.headers['Content-Type'] });
    const name = decodeURIComponent(opts.headers['X-Filename']);
    if (name === 'bad.bin') return { ok: false, status: 500, json: async () => ({}) };
    return { ok: true, json: async () => ({ path: '/art/' + name }) };
  };
  const flush = async () => { for (let i = 0; i < 10; i++) await new Promise((r) => setImmediate(r)); };
  const view = doc.getElementById('chat-view');
  const fileEvent = (type, files, types) => {
    const ev = new window.Event(type, { bubbles: true, cancelable: true });
    Object.defineProperty(ev, 'dataTransfer', { value: {
      files, types: types || (files.length ? ['Files'] : ['text/plain']), dropEffect: 'none' } });
    return ev;
  };
  const dropOn = (node, files, types) => { const ev = fileEvent('drop', files, types); node.dispatchEvent(ev); return ev; };
  const png = { name: 'shot.png', type: 'image/png' };
  const md = { name: 'notes.md', type: '' };

  T.selectedId = 'FD-1';
  T.applyChatView();
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/fd', terminal_id: 'T-FD',
    agent_kind: 'claude-code', events: [] });
  const over = fileEvent('dragover', []);
  over.dataTransfer.types = ['Files'];
  view.dispatchEvent(over);
  check('dragover accepts a file drag', over.defaultPrevented && over.dataTransfer.dropEffect === 'copy');
  check('dragover highlights the view', view.classList.contains('drop-target'));
  input.value = 'look at  please';
  input.setSelectionRange(8, 8);
  const ev1 = dropOn(log, [png, md]);
  check('a drop on the log is caught (no navigation)', ev1.defaultPrevented);
  check('drop clears the highlight', !view.classList.contains('drop-target'));
  await flush();
  check('each file is uploaded to the session artifacts', uploads.length === 2
    && uploads[0].url === '/artifacts/FD-1' && uploads[1].type === 'application/octet-stream');
  check('paths insert at the caret, not sent', input.value === 'look at /art/shot.png /art/notes.md please');
  check('caret lands after the inserted paths', input.selectionStart === 'look at /art/shot.png /art/notes.md'.length);
  check('the draft is updated', T.chatDrafts.get('FD-1') === input.value);

  input.value = 'see';
  input.setSelectionRange(3, 3);
  uploads.length = 0;
  dropOn(view, [{ name: 'bad.bin', type: '' }, { name: 'my file.txt', type: 'text/plain' }]);
  await flush();
  check('failed uploads are skipped; paths are shell-escaped, spaced, trailing space', input.value === 'see /art/my\\ file.txt ');
  // CROW-1587: the failure is named, not swallowed, and the rest of the batch still lands.
  const failAlert = () => doc.querySelector('.modal-dialog-backdrop');
  const closeAlert = () => { const b = failAlert(); if (b) b.querySelector('.text-prompt-btn.primary').click(); };
  check('a failed upload shows an alert naming the file and why', !!failAlert()
    && /Couldn’t attach bad\.bin: upload failed \(HTTP 500\)/.test(failAlert().textContent));
  closeAlert();

  const textDrop = dropOn(view, [], ['text/plain']);
  check('a non-file drop is left to the browser', !textDrop.defaultPrevented);

  // No target terminal: composer disabled → still swallowed, nothing uploaded.
  T.selectedId = 'FD-2';
  T.applyChatView();
  input.value = '';
  uploads.length = 0;
  const over2 = fileEvent('dragover', []);
  over2.dataTransfer.types = ['Files'];
  view.dispatchEvent(over2);
  check('no terminal: dragover still blocks navigation, shows no-drop', over2.defaultPrevented
    && over2.dataTransfer.dropEffect === 'none' && !view.classList.contains('drop-target'));
  const ev2 = dropOn(view, [png]);
  await flush();
  check('no terminal: drop is prevented but nothing uploads or inserts', ev2.defaultPrevented
    && uploads.length === 0 && input.value === '');

  // Paste a screenshot (image file, no text) → uploaded; a text paste stays native.
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/fd2', terminal_id: 'T-FD2',
    agent_kind: 'claude-code', events: [] });
  const pasteEvent = (files, types) => {
    const ev = new window.Event('paste', { bubbles: true, cancelable: true });
    Object.defineProperty(ev, 'clipboardData', { value: { files, types } });
    return ev;
  };
  const p1 = pasteEvent([png], ['Files']);
  input.dispatchEvent(p1);
  await flush();
  check('pasting an image uploads and inserts it', p1.defaultPrevented && input.value === '/art/shot.png ');
  const p2 = pasteEvent([png], ['text/plain', 'Files']);
  input.dispatchEvent(p2);
  check('a paste with text stays native', !p2.defaultPrevented);

  // Session switched mid-upload: the path goes to the uploading session's draft.
  let release;
  window.fetch = (url) => /^\/dictation/.test(url) ? Promise.reject(new Error('none')) : new Promise((r) => { release = () => r({ ok: true, json: async () => ({ path: '/art/late.png' }) }); });
  input.value = 'mine';
  dropOn(view, [png]);
  await flush();
  T.selectedId = 'FD-3';
  T.applyChatView();
  release();
  await flush();
  check('a mid-upload switch does not insert into the other session', input.value === '');
  check('…the path lands in the uploading session\'s draft', T.chatDrafts.get('FD-2') === 'mine /art/late.png ');

  // ---- Dictation (dictation.js) ----
  console.log('dictation in the composer');
  {
    const mics = [];
    const on = () => mics.filter((m) => m.on).length;
    const said = [];
    Object.defineProperty(window.navigator, 'mediaDevices', { configurable: true, value: { getUserMedia: async () => {
      const t = { on: true, stop() { this.on = false; } };
      mics.push(t);
      return { getTracks: () => [t] };
    } } });
    window.MediaRecorder = function () {
      this.state = 'inactive';
      this.start = () => { this.state = 'recording'; };
      this.stop = () => { this.state = 'inactive'; setImmediate(() => { this.ondataavailable({ data: new window.Blob(['x']) }); this.onstop(); }); };
    };
    window.Blob.prototype.arrayBuffer = async () => new ArrayBuffer(1);
    window.OfflineAudioContext = function () {
      this.decodeAudioData = async () => ({ length: 1, numberOfChannels: 1, getChannelData: () => Float32Array.of(0.5) });
    };
    // crowd answers when `said` is released.
    window.fetch = async (url, init) => ({ ok: true, status: 200, json: async () => {
      if (!/^\/dictation/.test(url)) return {};
      if (!init.method) return { available: true };
      await new Promise((r) => said.push(r));
      return { text: 'the header overlaps' };
    } });
    const settle = async () => { for (let i = 0; i < 20; i++) await new Promise((r) => setImmediate(r)); };
    const sent = [];
    T.rpc = async (method, params) => { if (method === 'send') sent.push(params); return {}; };
    const show = async (id) => {
      T.selectedId = id;
      T.applyChatView();
      T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/' + id, terminal_id: 'T-' + id,
        agent_kind: 'claude-code', events: [] });
      await settle();
    };
    const type = (text, caret) => {
      input.value = text;
      input.setSelectionRange(caret, caret);
      input.dispatchEvent(new window.Event('input', { bubbles: true }));
    };
    const mic = () => doc.querySelector('#chat-composer .nb-mic');
    const send = doc.getElementById('chat-send');

    await show('DI-1');
    check('the microphone shows where crowd can transcribe', !mic().hidden && !mic().disabled);
    type('Fix it. Then test', 7);
    mic().click(); await settle();
    check('it listens, and Send waits', on() === 1 && mic().classList.contains('nb-mic-on') && send.disabled);
    const heard = () => doc.querySelector('#chat-composer .compose-box .nb-mic-heard');
    T.chatDictation().dictation.heard = 'the head';
    T.chatDictation().place.changed();
    check('the words so far show under the text, outside it', !heard().hidden && heard().textContent === 'the head'
      && input.value === 'Fix it. Then test');
    await T.sendChatMessage();
    mic().click(); await settle();
    check('Send still waits for the words', on() === 0 && send.disabled && said.length === 1);
    await T.sendChatMessage();
    check('Enter sends nothing meanwhile', sent.length === 0 && input.value === 'Fix it. Then test');
    said.pop()(); await settle();
    check('the words land at the caret', input.value === 'Fix it. the header overlaps Then test' && !send.disabled && heard().hidden);
    await T.sendChatMessage();
    check('and Send sends them', sent.length === 1 && sent[0].session_id === 'DI-1'
      && sent[0].text === 'Fix it. the header overlaps Then test\n');

    type('one two', 3);
    mic().click(); await settle();
    const switched = show('DI-2');
    check('switching sessions lets go of the microphone at once', on() === 0);
    await switched;
    type('mine', 4);
    check('the other box can be dictated into and sent', !mic().disabled && !mic().classList.contains('nb-mic-on') && !send.disabled);
    said.pop()(); await settle();
    check('the words are not in the other session\'s box', input.value === 'mine');
    check('…they are in the draft they were said into, at its caret', T.chatDrafts.get('DI-1') === 'one the header overlaps two');
    await show('DI-1');
    check('…and in its box when you come back', input.value === 'one the header overlaps two');

    // Chat stays loaded behind a board and the terminal: the box is only hidden.
    type('', 0);
    mic().click(); await settle();
    T.selectBoard('tickets');
    check('a board lets go of it at once', on() === 0);
    await settle();
    said.pop()(); await settle();
    T.selectedBoard = null;
    await show('DI-1');
    check('…and the words are in the box', input.value === 'the header overlaps');
    type('', 0);
    mic().click(); await settle();
    T.setChatViewActive(false);
    T.applyChatView();
    check('so does the terminal', on() === 0);
    await settle();
    said.pop()(); await settle();
    T.setChatViewActive(true);
    T.applyChatView(); await settle();
    check('…and the words are in the box', input.value === 'the header overlaps');
    type('', 0);
    delete window.MediaRecorder;
    window.fetch = () => Promise.reject(new Error('none'));
  }

  // ---- Attach button (CROW-1587) ----
  console.log('attach button in the composer (CROW-1587)');
  T.selectedId = 'FP-1';
  T.applyChatView();
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/fp', terminal_id: 'T-FP',
    agent_kind: 'claude-code', events: [] });
  const attachBtn = doc.getElementById('chat-attach');
  const fileInput = doc.getElementById('chat-file-input');
  const sendBtn = doc.getElementById('chat-send');
  check('an attach button sits in the box with Send', !!attachBtn && attachBtn.closest('.compose-box').contains(sendBtn)
    && attachBtn.type === 'button' && attachBtn.getAttribute('aria-label') === 'Attach files');
  check('…backed by a hidden multi-file input', !!fileInput && fileInput.type === 'file' && fileInput.multiple
    && fileInput.classList.contains('file-picker-input'));
  check('enabled once the transcript names a terminal', attachBtn.disabled === false);
  let opened = 0;
  fileInput.click = () => { opened++; };
  attachBtn.click();
  check('clicking it opens the picker', opened === 1);

  const pick = (input, files) => {
    Object.defineProperty(input, 'files', { configurable: true, value: files });
    input.dispatchEvent(new window.Event('change', { bubbles: true }));
  };
  const okFetch = () => {
    uploads.length = 0;
    window.fetch = async (url, opts) => {
      const name = decodeURIComponent(opts.headers['X-Filename']);
      uploads.push({ url, name, type: opts.headers['Content-Type'], body: opts.body });
      if (name === 'huge.zip') return { ok: false, status: 413, json: async () => ({}) };
      return { ok: true, json: async () => ({ path: '/art/' + name }) };
    };
  };
  okFetch();
  input.value = 'check';
  input.setSelectionRange(5, 5);
  pick(fileInput, [{ name: 'a.txt', type: 'text/plain', size: 10 }, { name: 'b c.png', type: 'image/png', size: 20 }]);
  await flush();
  check('picked files go to the session artifacts', uploads.length === 2 && uploads[0].url === '/artifacts/FP-1');
  check('…and their paths insert at the caret, not sent', input.value === 'check /art/a.txt /art/b\\ c.png ');
  check('…and update the draft', T.chatDrafts.get('FP-1') === input.value);
  check('the input is reset so the same file can be picked again', fileInput.value === '');
  check('a clean pick focuses the composer on desktop', doc.activeElement === input);

  okFetch();
  input.value = '';
  pick(fileInput, [{ name: 'huge.zip', type: 'application/zip', size: 5 }, { name: 'ok.md', type: '', size: 3 }]);
  await flush();
  check('a 413 is named as over the cap, the rest of the pick still lands',
    input.value === '/art/ok.md ' && !!failAlert()
    && /Couldn’t attach huge\.zip: over the 10 MB upload limit/.test(failAlert().textContent));
  check('…and the alert keeps focus (the composer does not take it back)',
    doc.activeElement === failAlert().querySelector('.text-prompt-btn.primary'));
  closeAlert();

  okFetch();
  input.value = '';
  pick(fileInput, [{ name: 'big.zip', type: 'application/zip', size: 11 * 1024 * 1024 },
    { name: 'x.bin', type: '', size: 11 * 1024 * 1024 }]);
  await flush();
  check('a file over 10 MB is refused before it is sent', uploads.length === 0 && input.value === '');
  check('…and several failures share one alert', !!failAlert() && doc.querySelectorAll('.modal-dialog-backdrop').length === 1
    && /Couldn’t attach 2 files: big\.zip \(over the 10 MB upload limit\); x\.bin/.test(failAlert().textContent));
  closeAlert();

  // HEIC → JPEG through a mocked canvas; everything else is left alone.
  console.log('HEIC photos are re-encoded to JPEG (CROW-1587)');
  const objUrls = [];
  const revoked = [];
  window.URL.createObjectURL = (f) => { objUrls.push(f); return 'blob:fake-' + objUrls.length; };
  window.URL.revokeObjectURL = (u) => { revoked.push(u); };
  let decodeOk = true;
  const RealImage = window.Image;
  window.Image = function () {
    const im = { naturalWidth: 8000, naturalHeight: 6000 };
    Object.defineProperty(im, 'src', { set(v) { this._src = v; setImmediate(() => (decodeOk ? this.onload() : this.onerror())); } });
    return im;
  };
  const drawn = [];
  const protoCanvas = window.HTMLCanvasElement.prototype;
  const realGetContext = protoCanvas.getContext;
  const realToBlob = protoCanvas.toBlob;
  protoCanvas.getContext = function () { const c = this; return { drawImage: (img, x, y, w, h) => drawn.push([c.width, c.height, w, h]) }; };
  protoCanvas.toBlob = function (cb, type, q) { cb(new window.Blob(['jpegbytes'], { type })); };

  okFetch();
  input.value = '';
  const heic = new window.File(['heicbytes'], 'IMG_0001.HEIC', { type: 'image/heic' });
  pick(fileInput, [heic]);
  await flush();
  check('a HEIC photo uploads as JPEG', uploads.length === 1 && uploads[0].type === 'image/jpeg'
    && uploads[0].name === 'IMG_0001.jpg' && input.value === '/art/IMG_0001.jpg ');
  check('…scaled to fit a 4096px edge (iOS canvas cap)', drawn.length === 1
    && drawn[0][0] === 4096 && drawn[0][1] === 3072);
  check('…and the object URL is released', revoked.length === 1 && revoked[0] === 'blob:fake-1');

  okFetch();
  objUrls.length = 0;
  input.value = '';
  pick(fileInput, [new window.File(['x'], 'photo.heif', { type: '' }), new window.File(['p'], 'shot.png', { type: 'image/png' })]);
  await flush();
  check('a .heif name with no type converts too; a PNG is left untouched',
    objUrls.length === 1 && uploads[0].name === 'photo.jpg' && uploads[1].name === 'shot.png'
    && uploads[1].type === 'image/png');

  okFetch();
  decodeOk = false;
  input.value = '';
  pick(fileInput, [heic]);
  await flush();
  check('a browser that cannot decode HEIC uploads the original', uploads.length === 1
    && uploads[0].name === 'IMG_0001.HEIC' && uploads[0].type === 'image/heic' && uploads[0].body === heic);
  window.Image = RealImage;
  protoCanvas.getContext = realGetContext;
  protoCanvas.toBlob = realToBlob;
  delete window.URL.createObjectURL;
  delete window.URL.revokeObjectURL;

  // No target terminal: the button is disabled and opens nothing.
  T.selectedId = 'FP-2';
  T.applyChatView();
  check('no terminal: the attach button is disabled', doc.getElementById('chat-attach').disabled === true);
  opened = 0;
  doc.getElementById('chat-attach').disabled = false; // even if forced, the guard holds
  doc.getElementById('chat-attach').click();
  check('no terminal: nothing opens', opened === 0);
  okFetch();
  input.value = '';
  pick(fileInput, [{ name: 'late.txt', type: 'text/plain', size: 1 }]);
  await flush();
  check('no terminal: a pick that lands anyway uploads nothing', uploads.length === 0 && input.value === '');
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/fp2', terminal_id: 'T-FP2',
    agent_kind: 'claude-code', events: [] });
  check('the button enables when a terminal appears', doc.getElementById('chat-attach').disabled === false);

  check('insertChatText: empty composer', T.insertChatText('', 0, 0, '/a').value === '/a ');
  check('insertChatText: after a newline adds no leading space', T.insertChatText('x\n', 2, 2, '/a').value === 'x\n/a ');
  check('insertChatText: replaces a selection', T.insertChatText('a SEL b', 2, 5, '/p').value === 'a /p b');
  delete window.fetch;

  console.log('chat view flag (crow ui set --chat-view)');
  const app = doc.getElementById('app');
  T.rpc = pending;
  console.log('speech stops on switch');
  T.rpc = pending;
  T.setChatViewActive(true);
  T.selectedId = 'V-1';
  T.applyChatView();
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/v', terminal_id: 'T-V',
    agent_kind: 'claude-code', events: [{ kind: 'assistant', text: 'Read me.' }] });
  const vBtn = () => doc.querySelector('#chat-log .chat-msg-listen');
  let before = synth.cancels;
  const v1 = vBtn();
  v1.click();
  T.applyChatPage(T.chatState, { supported: true, reset: false, cursor: 2, events: [] });
  check('a poll leaves speech alone', v1.classList.contains('speaking') && synth.cancels === before);
  T.selectedId = 'V-2';
  T.applyChatView();
  check('switching session cancels speech', synth.cancels === before + 1 && synth.queue.length === 0);
  T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/v2', terminal_id: 'T-V',
    agent_kind: 'claude-code', events: [{ kind: 'assistant', text: 'Read me too.' }] });
  before = synth.cancels;
  vBtn().click();
  T.setChatViewActive(false);
  T.applyChatView();
  check('leaving Chat for the terminal cancels speech', synth.cancels === before + 1 && synth.queue.length === 0);
  T.setChatViewActive(true);
  // The exits that don't go through applyChatView. Each speaks a fresh reply
  // first; the rest of the exit's repaint may throw in jsdom, which is fine.
  const exitStops = (name, exit) => {
    T.selectedId = 'V-3';
    T.applyChatView();
    T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/v3-' + name, terminal_id: 'T-V',
      agent_kind: 'claude-code', events: [{ kind: 'assistant', text: 'Keep talking.' }] });
    const btn = vBtn();
    btn.click();
    const n = synth.cancels;
    try { exit(); } catch (_) { /* unrelated repaint in jsdom */ }
    check(name + ' cancels speech', synth.cancels === n + 1 && synth.queue.length === 0
      && !btn.classList.contains('speaking'));
  };
  exitStops('opening a board', () => T.selectBoard('tickets'));
  exitStops('the empty-detail state', () => T.showEmptyDetail('Select a session'));
  exitStops('session expiry (CROW-1460 scrim)', () => T.clearPageDataOnExpiry());


  console.log('auto-read (#1489)');
  {
    T.chatViewFlag = true;
    T.setChatViewActive(true);
    T.selectedId = 'AR-1';
    T.applyChatView();
    const st = T.chatState;
    let cur = 1;
    const page = (events, reset) => T.applyChatPage(st, { supported: true, reset: !!reset, cursor: cur++,
      path: '/ar', terminal_id: 'T-AR', agent_kind: 'claude-code', events });
    const reply = (text) => ({ kind: 'assistant', text });
    const chip = (text) => [...doc.querySelectorAll('#chat-log .chat-assistant')]
      .find((b) => b.querySelector('.chat-msg-body').textContent.trim() === text).querySelector('.chat-msg-listen');
    const reset = () => { synth.queue.length = 0; synth.spoken.length = 0; };
    reset();

    check('off by default (nothing stored)', T.chatAutoRead === false
      && window.localStorage.getItem('crow.chat.autoRead') === null);
    page([reply('Backlog one.'), reply('Backlog two.')], true);
    page([reply('Arrives while off.')]);
    check('nothing is read while it is off', synth.spoken.length === 0);

    const header = doc.getElementById('detail-header');
    header.innerHTML = '';
    const ctl = T.chatAutoReadControl();
    check('the header shows the toggle in Chat', ctl && ctl.id === 'chat-auto-read'
      && ctl.getAttribute('aria-pressed') === 'false' && /Auto-read/.test(ctl.textContent));
    header.appendChild(ctl);
    T.chatSpeechUnlocked = false;
    ctl.click();
    check('turning it on presses the toggle and stores it', T.chatAutoRead === true
      && ctl.getAttribute('aria-pressed') === 'true' && ctl.classList.contains('active')
      && window.localStorage.getItem('crow.chat.autoRead') === '1');
    check('…and speaks one silent utterance inside the tap (the iOS unlock)',
      synth.queue.length === 1 && synth.queue[0].text === ' ' && synth.queue[0].volume === 0);
    reset();

    page([reply('Old one.'), reply('Old two.')], true);
    check('a reset page (opening Chat, a switch) never reads the backlog', synth.spoken.length === 0);

    page([{ kind: 'user', text: 'go' }, reply('First reply.'), { kind: 'tool_call', tool_name: 'Bash', text: 'ls' },
      reply('Second reply.')]);
    check('a new reply is read as the poll delivers it, through Listen (its chip reads Stop)',
      JSON.stringify(synth.spoken) === JSON.stringify(['First reply.'])
      && chip('First reply.').classList.contains('speaking'));
    check('a second reply in the same page waits its turn', T.chatAutoReadQueue.length === 1
      && !chip('Second reply.').classList.contains('speaking'));
    let c0 = synth.cancels;
    synth.endAll();
    check('the next reply starts when the playing one ends, with no cancel',
      JSON.stringify(synth.spoken) === JSON.stringify(['First reply.', 'Second reply.'])
      && chip('Second reply.').classList.contains('speaking') && !chip('First reply.').classList.contains('speaking')
      && synth.cancels === c0);
    page([reply('Third reply.')]);
    check('a reply that arrives mid-playback is queued, not cut in',
      synth.spoken.length === 2 && T.chatAutoReadQueue.length === 1 && synth.cancels === c0);

    chip('Second reply.').click(); // Stop
    check('Stop silences the playing reply and drops the queue', synth.cancels === c0 + 1
      && synth.queue.length === 0 && T.chatAutoReadQueue.length === 0
      && !chip('Second reply.').classList.contains('speaking'));
    synth.endAll();
    check('…so the queued reply is never read', !synth.spoken.includes('Third reply.'));
    check('…and auto-read stays on', T.chatAutoRead === true && ctl.getAttribute('aria-pressed') === 'true');
    page([reply('After stop.')]);
    check('the next reply to arrive after Stop is read', synth.spoken[synth.spoken.length - 1] === 'After stop.');
    synth.endAll();

    reset();
    chip('Old one.').click(); // a manual Listen
    page([reply('Behind a Listen.')]);
    check('a reply that arrives during a Listen waits behind it',
      JSON.stringify(synth.spoken) === JSON.stringify(['Old one.']) && T.chatAutoReadQueue.length === 1);
    synth.endAll();
    check('…and is read once the Listen ends', synth.spoken[1] === 'Behind a Listen.');
    synth.endAll();

    reset();
    page([reply('Playing A.'), reply('Queued B.')]);
    chip('Old two.').click(); // Listen on another bubble
    check('Listen on another bubble takes over and drops the queue',
      T.chatAutoReadQueue.length === 0 && chip('Old two.').classList.contains('speaking'));
    synth.endAll();
    check('…so the dropped reply stays quiet', !synth.spoken.includes('Queued B.'));

    reset();
    page([reply('Before switch.'), reply('Queued at switch.')]);
    c0 = synth.cancels;
    T.selectedId = 'AR-2';
    T.applyChatView();
    synth.endAll();
    check('switching session cancels speech and clears the queue', synth.cancels === c0 + 1
      && T.chatAutoReadQueue.length === 0 && !synth.spoken.includes('Queued at switch.'));
    T.selectedId = 'AR-1';
    T.applyChatView(); // a fresh state for AR-1
    T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: 1, path: '/ar', terminal_id: 'T-AR', events: [] });
    const st2 = T.chatState;
    const page2 = (events) => T.applyChatPage(st2, { supported: true, reset: false, cursor: ++cur, events });

    reset();
    page2([reply('Auto one.'), reply('Auto two.')]);
    c0 = synth.cancels;
    ctl.click(); // off
    check('turning it off stops what it was reading and clears the queue', T.chatAutoRead === false
      && synth.cancels === c0 + 1 && T.chatAutoReadQueue.length === 0
      && ctl.getAttribute('aria-pressed') === 'false' && window.localStorage.getItem('crow.chat.autoRead') === '0');
    page2([reply('While off again.')]);
    check('…and nothing new is read', !synth.spoken.includes('While off again.'));
    chip('Auto one.').click();
    c0 = synth.cancels;
    ctl.click(); // on
    ctl.click(); // off again, while a manual Listen plays
    check('turning it off leaves a Listen the user started playing',
      synth.cancels === c0 && chip('Auto one.').classList.contains('speaking'));
    T.stopChatSpeech();

    reset();
    T.setChatAutoRead(true);
    T.chatSpeechUnlocked = false; // a reload with auto-read already on
    page2([reply('Before any tap.')]);
    check('after a reload with it on, a reply before the first tap is not started (no stuck run)',
      synth.spoken.length === 0 && T.chatAutoReadQueue.length === 0
      && !chip('Before any tap.').classList.contains('speaking'));
    doc.body.dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
    doc.body.dispatchEvent(new window.MouseEvent('click', { bubbles: true }));
    check('…the first tap anywhere unlocks speech (once)',
      synth.queue.length === 1 && synth.queue[0].volume === 0);
    page2([reply('After the tap.')]);
    check('…and the next reply after it is read', synth.spoken[synth.spoken.length - 1] === 'After the tap.'
      && !synth.spoken.includes('Before any tap.'));
    T.stopChatSpeech();
    reset();

    const realSet = window.Storage.prototype.setItem;
    window.Storage.prototype.setItem = () => { throw new Error('blocked'); };
    let threw = false;
    try { T.setChatAutoRead(false); } catch (_) { threw = true; }
    window.Storage.prototype.setItem = realSet;
    check('blocked storage never throws', !threw && T.chatAutoRead === false);

    T.setChatViewActive(false);
    check('no toggle in terminal mode', T.chatAutoReadControl() === null);
    T.setChatViewActive(true);
    const saved = window.speechSynthesis;
    delete window.speechSynthesis;
    check('no toggle in a browser without speech', T.chatAutoReadControl() === null);
    window.speechSynthesis = saved;
  }

  console.log('follow (#1507)');
  {
    T.chatViewFlag = true;
    T.setChatViewActive(true);
    const followSessions = ['FA', 'FB', 'FC', 'FD', 'FX', 'FY'].map((id) => ({ id, name: id, status: 'active' }));
    T.sessions = followSessions;
    // selectSession as far as Chat is concerned (the real one also repaints the
    // sidebar and terminal, which jsdom can't): bind the session, apply Chat.
    const switches = [];
    T.selectSession = (id) => { switches.push(id); T.selectedId = id; T.applyChatView(); };
    const go = (id) => { T.selectedId = id; T.applyChatView(); }; // a manual switch
    let cur = 1;
    const reply = (text) => ({ kind: 'assistant', text });
    const first = (events) => T.applyChatPage(T.chatState, { supported: true, reset: true, cursor: cur++,
      path: '/f-' + T.chatState.sessionId, terminal_id: 'T-F', agent_kind: 'claude-code', events });
    const next = (events) => T.applyChatPage(T.chatState, { supported: true, reset: false, cursor: cur++, events });
    const chip = (text) => [...doc.querySelectorAll('#chat-log .chat-assistant')]
      .find((b) => b.querySelector('.chat-msg-body').textContent.trim() === text).querySelector('.chat-msg-listen');
    const reset = () => { synth.queue.length = 0; synth.spoken.length = 0; };
    const idle = () => { T.chatLastInteractionAt = 0; };
    const input = doc.getElementById('chat-input');
    T.setChatAutoRead(false);
    T.stopChatSpeech();
    go('FA');
    first([reply('A backlog.')]);
    reset();

    check('off by default (nothing stored)', T.chatFollow === false
      && window.localStorage.getItem('crow.chat.follow') === null);
    const header = doc.getElementById('detail-header');
    try { T.renderHeader({ id: 'FA', name: 'FA', status: 'active' }); } catch (_) { /* unrelated rows */ }
    const pills = [...header.querySelectorAll('.detail-top > button')].map((b) => b.id);
    check('the Follow pill sits right after Auto-read in the header',
      pills.indexOf('chat-follow') === pills.indexOf('chat-auto-read') + 1 && pills.indexOf('chat-auto-read') >= 0);
    const ctl = header.querySelector('#chat-follow');
    check('…unpressed, labelled Follow', ctl && ctl.getAttribute('aria-pressed') === 'false'
      && /Follow/.test(ctl.textContent));

    T.chatSpeechUnlocked = true;
    ctl.click();
    check('turning it on presses it and stores it', T.chatFollow === true
      && ctl.getAttribute('aria-pressed') === 'true' && window.localStorage.getItem('crow.chat.follow') === '1');
    check('…muted while Auto-read is off', ctl.classList.contains('dormant'));
    T.emitEvent('taskComplete', 'FB');
    check('with Auto-read off, an event switches nothing', T.chatFollowQueue.length === 0 && switches.length === 0);

    header.querySelector('#chat-auto-read').click();
    check('turning Auto-read on wakes Follow', T.chatAutoRead === true && !ctl.classList.contains('dormant'));
    reset();

    T.emitEvent('checksFailing', 'FB');
    T.emitEvent('changesRequested', 'FB');
    T.emitEvent('reviewRequested', 'FB');
    check('checks, changes requested and reviews are not followed', T.chatFollowQueue.length === 0);
    T.emitEvent('taskComplete', 'FA');
    check('the selected session is not followed (auto-read hears it)', T.chatFollowQueue.length === 0);
    T.emitEvent('taskComplete', 'NOPE');
    check('an unknown session is not followed', T.chatFollowQueue.length === 0);
    T.emitEvent('taskComplete', 'FB');
    T.emitEvent('agentWaiting', 'FB');
    check('done or needs-you for another session is queued once', T.chatFollowQueue.length === 1
      && T.chatFollowQueue[0] === 'FB' && switches.length === 0);

    T.chatLastInteractionAt = Date.now();
    T.tryChatFollow();
    check('no switch right after the user touches the page', switches.length === 0 && T.chatFollowQueue.length === 1);
    idle();
    input.value = 'half a thought';
    T.tryChatFollow();
    check('no switch while the composer holds a draft', switches.length === 0 && T.chatFollowQueue.length === 1);
    input.value = '';
    let hidden = true;
    Object.defineProperty(doc, 'hidden', { configurable: true, get: () => hidden });
    T.tryChatFollow();
    check('no switch while the tab is hidden', switches.length === 0);
    hidden = false;
    doc.dispatchEvent(new window.Event('visibilitychange'));
    T.tryChatFollow();
    check('…nor right after coming back to it', switches.length === 0);
    idle();
    const sw = doc.getElementById('session-switcher');
    sw.hidden = false;
    T.tryChatFollow();
    check('no switch while the session switcher is open', switches.length === 0);
    sw.hidden = true;
    T.tryChatFollow();
    check('…the held switch goes once the guard clears', JSON.stringify(switches) === '["FB"]'
      && T.selectedId === 'FB' && T.chatFollowQueue.length === 0 && T.chatFollowArrival === 'FB');

    first([reply('B older.'), { kind: 'user', text: 'ok' }, reply('B latest.')]);
    check('on arrival, the latest reply is read (and only that one)',
      JSON.stringify(synth.spoken) === '["B latest."]' && chip('B latest.').classList.contains('speaking')
      && T.chatFollowArrival === null);
    synth.endAll();
    first([reply('B older.'), reply('B latest.')]);
    check('…once: a later reset page for it reads nothing', synth.spoken.length === 1);
    next([reply('B live.')]);
    check('…and new replies are read as usual after', synth.spoken[synth.spoken.length - 1] === 'B live.');

    // B's live reply is playing: C then D finish.
    T.emitEvent('taskComplete', 'FC');
    T.emitEvent('agentWaiting', 'FD');
    T.emitEvent('taskComplete', 'FC');
    T.tryChatFollow();
    check('a playing reply holds the switch; finishers queue oldest first',
      JSON.stringify(switches) === '["FB"]' && JSON.stringify([...T.chatFollowQueue]) === '["FC","FD"]');
    let c0 = synth.cancels;
    synth.endAll();
    check('when the reply ends, the next session is followed (no cancel)',
      JSON.stringify(switches) === '["FB","FC"]' && T.selectedId === 'FC' && synth.cancels === c0);
    T.tryChatFollow();
    check('…and the one after waits for its first page', JSON.stringify(switches) === '["FB","FC"]');
    first([reply('C reply.')]);
    check('C is read on arrival', synth.spoken[synth.spoken.length - 1] === 'C reply.');
    synth.endAll();
    check('…then D is followed', T.selectedId === 'FD');
    first([]);
    check('a first page with no reply reads nothing and frees the flag',
      T.chatFollowArrival === null && synth.spoken[synth.spoken.length - 1] === 'C reply.');

    // A Follow switch whose first page fails: the flag clears and the next
    // pending session is followed, rather than waiting for some later event.
    T.emitEvent('taskComplete', 'FA');
    T.emitEvent('taskComplete', 'FB');
    idle();
    T.tryChatFollow();
    check('(setup) A is followed, B waits', T.selectedId === 'FA' && T.chatFollowArrival === 'FA'
      && JSON.stringify([...T.chatFollowQueue]) === '["FB"]');
    T.chatState.inflight = false; // its real fetch (a never-answering stub) is abandoned
    let failOnce = true;
    T.rpc = () => (failOnce ? (failOnce = false, Promise.reject(new Error('transcript gone'))) : pending());
    await T.refreshChat();
    check('a failed first page frees the flag and follows the next session at once',
      T.selectedId === 'FB' && T.chatFollowArrival === 'FB' && T.chatFollowQueue.length === 0
      && switches[switches.length - 1] === 'FB');
    T.rpc = pending;
    first([reply('B after a failed A.')]);
    check('…and that session is read on arrival', synth.spoken[synth.spoken.length - 1] === 'B after a failed A.');
    synth.endAll();

    reset();
    T.chatFollowArrival = 'FX'; // a Follow switch to X is in flight…
    go('FY');                   // …and the user picks Y first
    first([reply('Y backlog.')]);
    check('a manual switch drops the one-shot and reads nothing already there',
      synth.spoken.length === 0 && T.chatFollowArrival === null);
    go('FX');
    first([reply('X backlog.')]);
    check('…nor does a manual switch (or a notification click) to the target', synth.spoken.length === 0);
    T.chatState = null;
    go('FX'); // a reload: a fresh state with no Follow switch behind it
    first([reply('X backlog.')]);
    check('a reload reads nothing already there', synth.spoken.length === 0);

    next([reply('X live.')]);
    T.emitEvent('taskComplete', 'FA');
    T.emitEvent('taskComplete', 'FB');
    chip('X live.').click(); // Stop
    check('Stop drops the pending switches, and Follow stays on',
      T.chatFollowQueue.length === 0 && T.chatFollow === true && T.selectedId === 'FX');
    synth.endAll();
    T.tryChatFollow();
    check('…so nothing is followed after it', T.selectedId === 'FX');

    T.emitEvent('taskComplete', 'FA');
    ctl.click(); // Follow off
    check('Follow off cancels pending switches', T.chatFollowQueue.length === 0 && T.chatFollow === false
      && window.localStorage.getItem('crow.chat.follow') === '0');
    T.emitEvent('taskComplete', 'FA');
    check('…and follows nothing new', T.chatFollowQueue.length === 0);
    ctl.click(); // on
    T.emitEvent('taskComplete', 'FA');
    T.setChatAutoRead(false);
    check('Auto-read off cancels pending switches', T.chatFollowQueue.length === 0
      && ctl.classList.contains('dormant'));
    T.setChatAutoRead(true);

    T.emitEvent('taskComplete', 'FA');
    T.setChatViewActive(false);
    T.applyChatView();
    check('switching to the terminal cancels pending switches', T.chatFollowQueue.length === 0);
    T.emitEvent('taskComplete', 'FA');
    check('…and nothing is followed from Terminal', T.chatFollowQueue.length === 0);
    T.setChatViewActive(true);
    // The exits that bypass applyChatView (#1488) drop waiting switches
    // themselves, with no later tryChatFollow needed to notice.
    const exitCancels = (name, exit) => {
      T.selectedBoard = null;
      T.sessions = followSessions; // expiry clears the page's session list
      go('FX');
      T.emitEvent('taskComplete', 'FA');
      const queued = T.chatFollowQueue.length === 1;
      const n = switches.length;
      try { exit(); } catch (_) { /* unrelated repaint in jsdom */ }
      check(name + ' drops waiting switches at once', queued && T.chatFollowQueue.length === 0
        && !T.chatFollowTimer && switches.length === n);
    };
    exitCancels('the empty-detail state', () => T.showEmptyDetail('Select a session'));
    exitCancels('session expiry (CROW-1460 scrim)', () => T.clearPageDataOnExpiry());
    exitCancels('opening a board (never pulled off a board)', () => T.selectBoard('tickets'));
    T.sessions = followSessions; // expiry cleared the page's session list
    T.emitEvent('taskComplete', 'FA');
    check('…and nothing is followed from a board', T.chatFollowQueue.length === 0);

    T.selectedBoard = null;
    go('FX');
    T.chatSpeechUnlocked = false; // a reload with both on, before the first tap
    T.emitEvent('taskComplete', 'FA');
    check('before the first tap, nothing is followed (its reply could not be read)',
      T.chatFollowQueue.length === 0);
    T.chatSpeechUnlocked = true;

    // The production pump, on fake timers (the file stubs setTimeout to a
    // no-op): emit → settle → switch, then a manual switch before the target's
    // first page lands must not orphan the rest of the queue.
    {
      const timers = new Map();
      let nextTimer = 1;
      const realST = window.setTimeout;
      const realCT = window.clearTimeout;
      window.setTimeout = (fn, ms) => { timers.set(nextTimer, fn); return nextTimer++; };
      window.clearTimeout = (id) => { timers.delete(id); };
      const fire = () => {
        const due = [...timers.values()];
        timers.clear();
        for (const fn of due) { try { fn(); } catch (_) { /* unrelated jsdom repaint */ } }
      };
      try {
        go('FA');
        first([reply('A again.')]);
        reset();
        idle();
        T.emitEvent('taskComplete', 'FB');
        T.emitEvent('taskComplete', 'FC');
        check('(pump) nothing switches before the settle delay', T.selectedId === 'FA' && T.chatFollowTimer !== null);
        fire();
        check('the settle timer follows the oldest session', T.selectedId === 'FB' && T.chatFollowArrival === 'FB'
          && JSON.stringify([...T.chatFollowQueue]) === '["FC"]');
        check('…and leaves a watchdog for the rest of the queue', T.chatFollowTimer !== null);
        go('FA'); // the user picks A before B's first page lands
        T.chatLastInteractionAt = Date.now(); // …with a click
        check('a manual switch drops the pending arrival', T.chatFollowArrival === null);
        fire();
        check('the watchdog holds while the user has just acted', T.selectedId === 'FA'
          && T.chatFollowQueue.length === 1 && T.chatFollowTimer !== null);
        idle();
        fire();
        check('…then follows the next session, with no other event to pump it',
          T.selectedId === 'FC' && T.chatFollowArrival === 'FC' && T.chatFollowQueue.length === 0);
        first([reply('C via the watchdog.')]);
        check('…and reads it on arrival', synth.spoken[synth.spoken.length - 1] === 'C via the watchdog.');
        T.stopChatSpeech();
        fire();
        check('an empty queue leaves no timer behind', T.chatFollowTimer === null && timers.size === 0);
      } finally {
        window.setTimeout = realST;
        window.clearTimeout = realCT;
      }
    }

    const realSet = window.Storage.prototype.setItem;
    window.Storage.prototype.setItem = () => { throw new Error('blocked'); };
    let threw = false;
    try { T.setChatFollow(false); } catch (_) { threw = true; }
    window.Storage.prototype.setItem = realSet;
    check('blocked storage never throws', !threw && T.chatFollow === false);
    check('…and the stored value is read inside try/catch, so blocked storage on load means off',
      fs.readFileSync(WEB + 'chat.js', 'utf8').includes(
        "try { chatFollow = localStorage.getItem(CHAT_FOLLOW_KEY) === '1'; } catch (_) { /* private mode */ }"));

    T.setChatViewActive(false);
    check('no Follow pill in terminal mode', T.chatFollowControl() === null);
    T.setChatViewActive(true);
    const saved = window.speechSynthesis;
    delete window.speechSynthesis;
    check('no Follow pill in a browser without speech', T.chatFollowControl() === null);
    window.speechSynthesis = saved;
    T.setChatAutoRead(false);
    T.stopChatSpeech();
    T.sessions = [];
  }

  const css = fs.readFileSync(WEB + 'app.css', 'utf8');
  // crow#1717: the chips and time moved inside the bubble, so the 64px gutter
  // beside it (and the hover bridge across it, #1504) is gone. jsdom does no
  // layout, so this pins the rules; the hover is a browser check.
  const rule = (sel) => {
    const i = css.indexOf('\n' + sel + ' {');
    return i < 0 ? '' : css.slice(i, css.indexOf('}', i));
  };
  const bubble = rule('.chat-msg');
  check('a bubble spans the column, with no gutter reserved beside it',
    bubble.includes('align-self: stretch;') && !/max-width/.test(bubble));
  check('nothing positions the chips outside the bubble',
    !/left: 100%|right: 100%|calc\(100% - 64px\)/.test(css)
    && !css.includes('@media (pointer: fine) and (min-width: 721px)'));
  const row = rule('.chat-msg-actions');
  check('desktop: the chip row floats into the bubble\'s top-right corner',
    row.includes('float: right;') && row.includes('display: flex;') && !/position: absolute/.test(row));
  // A code block or table is its own formatting context, which a float
  // narrows for its whole height (CSS 2.1 §9.5); leading one clears the row.
  check('a message that opens with a code block or table clears the row and keeps full width',
    css.includes('.chat-msg-actions + .chat-msg-body > :first-child:is(.chat-code-block, pre, table) { clear: right; }'));
  check('your message shows no muted or accent text: time and paste preview are secondary, links inherit',
    css.includes('.chat-user .chat-msg-time, .chat-user .chat-paste { color: var(--text-secondary); }')
    && css.includes('.chat-msg.chat-user a { color: inherit; }'));
  const inflowAt = css.indexOf('@media (pointer: coarse), (max-width: 720px) {\n  /* Under the text');
  const inflow = inflowAt < 0 ? '' : css.slice(inflowAt, css.indexOf('\n}', inflowAt));
  check('touch/narrow: the row drops under the text',
    inflow.includes('.chat-user, .chat-assistant { display: flex; flex-direction: column; }')
    && /float: none; order: 1;/.test(inflow));
  check('you and the agent differ by skin color, not side',
    /\n\.chat-user \{[^}]*background: var\(--msg-user-bg\)/.test(css)
    && /\n\.chat-assistant \{[^}]*background: var\(--msg-assistant-bg\)/.test(css)
    && !/\n\.chat-(user|assistant) \{[^}]*align-self/.test(css));
  check('table cells wrap between words, so a wide table scrolls',
    /\.chat-msg \.md th, \.chat-msg \.md td \{[^}]*overflow-wrap: normal/.test(css)
    && /\.chat-msg \.md table \{[^}]*overflow-x: auto/.test(css));
  check('the log is a column of at most 1200px, centered',
    /#chat-log \{[^}]*padding: 16px max\(16px, calc\(\(100% - 1200px\) \/ 2\)\) 8px;/.test(css));

  T.selectedId = 'F-1';
  T.setChatViewActive(true);
  T.chatViewFlag = null; // config not loaded yet
  check('no toggle before the config says it is on', T.chatToggleControl() === null);
  T.applyChatView();
  check('a sticky Chat mode still applies while the config loads', app.classList.contains('chat-active'));
  T.chatViewFlag = true;
  const tog = T.chatToggleControl();
  check('toggle shows when enabled', tog && tog.textContent.includes('Chat') && tog.textContent.includes('Terminal'));
  T.chatViewFlag = false;
  check('no toggle when disabled', T.chatToggleControl() === null);
  T.onChatConfigLoaded();
  check('turning the flag off sends Chat back to the terminal', !app.classList.contains('chat-active'));
  T.applyChatView();
  check('a sticky Chat mode is ignored while disabled', !app.classList.contains('chat-active'));
  const slotOff = T.chatHeaderMeter('F-1');
  check('no header meter while disabled', slotOff.hidden && !slotOff.textContent);
  T.chatViewFlag = true;
  T.onChatConfigLoaded();
  check('turning it back on restores the sticky Chat mode', app.classList.contains('chat-active'));

  // -------------------------------------------------------------------------
  console.log('question cards (CROW-1512)');
  {
    const QS = 'QQQQQQQQ-QQQQ-QQQQ-QQQQ-QQQQQQQQQQQQ';
    T.selectedId = QS;
    const qst = T.newChatState(QS);
    T.chatState = qst;
    const qlog = doc.getElementById('chat-log');
    const questions = [
      { question: 'Which color?', header: 'Color', multi_select: false,
        options: [{ label: 'Red', description: 'warm' }, { label: 'Blue', description: 'cool' }] },
      { question: 'Which toppings?', header: 'Toppings', multi_select: true,
        options: [{ label: 'Cheese', description: 'dairy' }, { label: 'Olives', description: '' }] },
    ];
    T.applyChatPage(qst, { supported: true, reset: true, cursor: 10, path: '/q.jsonl', terminal_id: 'TERM',
      events: [{ kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'tq1', text: 'Which color? (+1 more)', questions }] });
    const card = qlog.querySelector('.chat-question');
    check('a pending question renders expanded, not as a <details> row',
      card && card.classList.contains('pending') && !qlog.querySelector('details.chat-tool'));
    const sets = card.querySelectorAll('fieldset.chat-q');
    check('one fieldset per question, header chip and text', sets.length === 2
      && sets[0].querySelector('.chat-q-chip').textContent === 'Color'
      && sets[0].querySelector('.chat-q-text').textContent === 'Which color?');
    check('single-select is radios, multi-select is checkboxes',
      sets[0].querySelectorAll('input[type=radio]').length === 3
      && sets[1].querySelectorAll('input[type=checkbox]').length === 3);
    check('descriptions show under their labels', sets[0].querySelector('.chat-q-desc').textContent === 'warm');
    check('each question has an Other field', card.querySelectorAll('.chat-q-other-input').length === 2);
    check('status says the agent waits for an answer', doc.getElementById('chat-status').classList.contains('waiting')
      && !doc.getElementById('chat-status').classList.contains('busy')
      && !doc.querySelector('#chat-status .chat-working-mark')
      && doc.getElementById('chat-status').textContent === 'Waiting for your answer');
    const submit = card.querySelector('.chat-question-submit');
    check('Submit starts disabled', submit.disabled === true);

    const pick = (input) => { input.checked = true; input.dispatchEvent(new window.Event('change')); };
    pick(sets[0].querySelectorAll('input[type=radio]')[1]);
    check('Submit waits for every question', submit.disabled === true);
    check('a half-filled card holds Follow like a draft', T.chatQuestionHold() === 'draft');
    const other = sets[1].querySelector('.chat-q-other-input');
    other.value = 'Ham';
    other.dispatchEvent(new window.Event('input'));
    check('typing in Other selects it', sets[1].querySelectorAll('input[type=checkbox]')[2].checked === true);
    check('Submit enables once all are answered', submit.disabled === false);

    // A redraw (page reset) restores what was picked.
    T.applyChatPage(qst, { supported: true, reset: true, cursor: 10, path: '/q.jsonl', terminal_id: 'TERM',
      events: [{ kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'tq1', text: '', questions }] });
    const card2 = qlog.querySelector('.chat-question');
    check('a redrawn card keeps the picks', card2 !== card
      && card2.querySelectorAll('fieldset.chat-q')[0].querySelectorAll('input[type=radio]')[1].checked
      && card2.querySelector('.chat-q-other-input').value === ''
      && card2.querySelectorAll('.chat-q-other-input')[1].value === 'Ham');

    let release;
    const qcalls = [];
    T.rpc = (m, p) => { qcalls.push([m, p]); return new Promise((r) => { release = r; }); };
    const submit2 = card2.querySelector('.chat-question-submit');
    submit2.click();
    check('Submit sends answer-question with indices and Other text', qcalls.length === 1
      && qcalls[0][0] === 'answer-question' && qcalls[0][1].tool_id === 'tq1' && qcalls[0][1].session_id === QS
      && JSON.stringify(qcalls[0][1].answers) === JSON.stringify([{ selected: [1] }, { selected: [], other: 'Ham' }]));
    check('the card locks while it sends', submit2.disabled === true
      && [...card2.querySelectorAll('input')].every((i) => i.disabled));
    check('a send in flight holds Follow', T.chatQuestionHold() === 'sending');
    submit2.disabled = false; submit2.click();
    check('no double submit', qcalls.length === 1);
    release({ delivered: 'picker' });
    await new Promise((r) => setImmediate(r));
    check('after a send the card stays locked until the result', submit2.disabled === true
      && card2.classList.contains('pending') && T.chatQuestionHold() === null);

    T.applyChatPage(qst, { supported: true, reset: false, cursor: 20, events: [
      { kind: 'tool_result', tool_id: 'tq1', text: 'The user answered: …',
        answers: { 'Which color?': 'Blue', 'Which toppings?': 'Ham' } },
    ] });
    check('the result turns the card read-only with the answers', card2.classList.contains('answered')
      && !card2.querySelector('input') && card2.querySelectorAll('.chat-q-answer')[0].textContent === '→ Blue'
      && card2.querySelector('.chat-question-state').textContent === 'Answered from Chat');
    check('nothing pending: status no longer waits', !doc.getElementById('chat-status').classList.contains('waiting'));

    // Answered in the terminal: a later page closes a card Chat never sent.
    T.applyChatPage(qst, { supported: true, reset: false, cursor: 30, events: [
      { kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'tq2', text: '', questions: [questions[0]] } ] });
    const card3 = qlog.querySelectorAll('.chat-question')[1];
    pick(card3.querySelectorAll('input[type=radio]')[0]);
    T.applyChatPage(qst, { supported: true, reset: false, cursor: 40, events: [
      { kind: 'tool_result', tool_id: 'tq2', text: 'ok', answers: { 'Which color?': 'Red' } } ] });
    check('a terminal answer closes the card and says so', card3.classList.contains('answered')
      && card3.querySelector('.chat-question-state').textContent === 'Answered in terminal'
      && T.chatQuestionHold() === null);

    // Declined, and a send that failed.
    T.applyChatPage(qst, { supported: true, reset: false, cursor: 50, events: [
      { kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'tq3', text: '', questions: [questions[0]] } ] });
    const card4 = qlog.querySelectorAll('.chat-question')[2];
    pick(card4.querySelectorAll('input[type=radio]')[0]);
    T.rpc = async () => { throw new Error('The question isn’t open in the terminal.'); };
    card4.querySelector('.chat-question-submit').click();
    await new Promise((r) => setImmediate(r));
    check('a failed send unlocks the card and shows why',
      card4.querySelector('.chat-question-submit').disabled === false
      && /Not sent: The question/.test(card4.querySelector('.chat-question-note').textContent));
    T.applyChatPage(qst, { supported: true, reset: false, cursor: 60, events: [
      { kind: 'tool_result', tool_id: 'tq3', text: 'The user doesn’t want to proceed', is_error: true } ] });
    check('a declined question reads Declined', card4.classList.contains('declined')
      && card4.querySelector('.chat-question-state').textContent === 'Declined');

    // History: call and result on one backlog page render read-only at once.
    T.applyChatPage(qst, { supported: true, reset: true, cursor: 70, path: '/q.jsonl', events: [
      { kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'tq1', text: '', questions },
      { kind: 'tool_result', tool_id: 'tq1', text: 'ok', answers: { 'Which color?': 'Blue', 'Which toppings?': 'Cheese, Ham' } },
    ] });
    const hist = qlog.querySelector('.chat-question');
    check('history renders read-only with its answers', hist.classList.contains('answered')
      && !hist.querySelector('input') && hist.querySelector('.chat-question-state').textContent === 'Answered'
      && hist.querySelectorAll('.chat-q-answer')[1].textContent === '→ Cheese, Ham');
    // A result whose call fell before the tail window still draws its card.
    T.applyChatPage(qst, { supported: true, reset: true, cursor: 80, path: '/q.jsonl', events: [
      { kind: 'tool_result', tool_id: 'tq9', text: 'ok', questions: [questions[0]], answers: { 'Which color?': 'Red' } } ] });
    check('an orphan result with questions renders a read-only card',
      qlog.querySelectorAll('.chat-question.answered').length === 1 && !qlog.querySelector('details.chat-tool'));
    // Other tools are untouched.
    T.applyChatPage(qst, { supported: true, reset: true, cursor: 90, path: '/q.jsonl', events: [
      { kind: 'tool_call', tool_name: 'AskUserQuestion', tool_id: 'x', text: '{"questions":…' } ] });
    check('an AskUserQuestion without parsed questions stays a tool row', !!qlog.querySelector('details.chat-tool'));
  }

  if (failed) { console.log(failed + ' failed'); process.exit(1); }
  console.log('all passed');
})();
