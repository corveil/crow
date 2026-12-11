'use strict';
// Crow web UI — copy controls shared by the Chat view (chat.js) and the SDK
// session view (agent-timeline.js, crow#1739):
//   chatCopyButton(className, label, getText)  a Copy chip with "Copied" feedback
//   addChatCodeCopy(root)                      a Copy chip on each code block
//   chatSelectionIn(root)                      the selected text inside `root`
//   messageCopyMenu(node, getSource)           the desktop right-click menu
//
// A chip's label is CSS content (`.chat-copy::before`), never a text node, and
// the chip is user-select:none, so a drag selection, textContent, Listen and
// the copied text never pick it up. Styles: app.css (.chat-chip, .chat-copy,
// .chat-code-block); the SDK view's placement is in agent-view.css.

function chatCopyButton(className, label, getText) {
  const btn = document.createElement('button');
  btn.type = 'button';
  btn.className = className;
  btn.title = label;
  btn.setAttribute('aria-label', label);
  let timer = 0;
  btn.onclick = (e) => {
    e.preventDefault();
    e.stopPropagation();
    copyToClipboard(getText());
    btn.classList.add('copied');
    btn.setAttribute('aria-label', 'Copied');
    clearTimeout(timer);
    timer = setTimeout(() => {
      btn.classList.remove('copied');
      btn.setAttribute('aria-label', label);
    }, 1500);
  };
  return btn;
}

// Wrap each code block (markdown-it's <pre><code>, or the fallback's
// pre.chat-code) so it gets its own Copy, which copies just the block's
// contents — the rendered text is the fence body, minus fences and the
// language tag. The trailing newline is dropped so a pasted shell line
// doesn't run on its own. A block already wrapped is left alone, so calling
// this again on the same root never adds a second Copy.
function addChatCodeCopy(root) {
  for (const pre of [...root.querySelectorAll('pre')]) {
    if (pre.closest('.chat-paste')) continue; // a paste card has its own Copy
    if (pre.parentNode && pre.parentNode.classList && pre.parentNode.classList.contains('chat-code-block')) continue;
    const wrap = el('div', 'chat-code-block');
    pre.parentNode.insertBefore(wrap, pre);
    wrap.appendChild(pre);
    wrap.appendChild(chatCopyButton('chat-chip chat-copy chat-code-copy', 'Copy code',
      () => pre.textContent.replace(/\n$/, '')));
  }
}

// Selected text inside `root`, or '' when the selection is empty or elsewhere.
function chatSelectionIn(root) {
  const sel = window.getSelection && window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return '';
  const range = sel.getRangeAt(0);
  return root.contains(range.commonAncestorContainer) ? sel.toString() : '';
}

// Desktop right-click on a message, like the terminal's menu: Copy (the
// selection inside it, offered only when there is one) and Copy as markdown
// (`getSource()`, the message as written). Not on touch: Android fires
// contextmenu for the long press that starts a text selection. Checked per
// event, so a convertible that switches pointer mid-transcript follows it.
// `getSource` returning null leaves the browser's own menu (the SDK view does
// that while a reply is still streaming).
function messageCopyMenu(node, getSource) {
  node.oncontextmenu = (e) => {
    if (isCoarsePointer()) return;
    const src = getSource();
    if (src == null) return;
    showCardMenu(e, [{ label: 'Copy', url: chatSelectionIn(node) }, { label: 'Copy as markdown', url: src }]);
  };
}
