// Components (crow#1638): rows and buttons the agent shows the operator in
// the SDK session view. A button's click sends its `message` as the
// operator's next message, so the agent gets an answer without the operator
// typing one.
//
// The agent shows one with Crow's own tool, `show_component`, on an
// in-process MCP server named `crow` (so Claude calls it
// `mcp__crow__show_component`). The bridge registers the server on every
// query and pre-approves the tool: showing a component changes nothing in
// the workspace. The tool only checks the spec and answers `{shown: true}` at
// once; it never waits for a click. The translator (runtime-events.mjs) emits
// the `component` item when that call's result comes back without an error,
// the way a TodoWrite becomes a `todo_list` item, so the item's id derives
// from the tool use id and the same frames always give the same events.
//
// A component is structured data, never markup: the view draws every string
// with `textContent`. `checkComponent` is the one check, used by the tool and
// by the translator. The tool's zod schema states the same caps for the model
// and for the MCP layer; a test keeps the two in step with schema.json.
//
// Only Node built-ins here: runtime-events.mjs imports this file, and
// scripts/build-agent-runtime.sh imports bridge.mjs (and so this file) with
// plain `node`. The SDK's `createSdkMcpServer` and `tool`, and zod, are
// passed in.

/** The in-process MCP server's name and its one tool. */
export const COMPONENT_SERVER = 'crow';
export const COMPONENT_TOOL = 'show_component';
/** The tool as Claude names it. */
export const COMPONENT_TOOL_NAME = `mcp__${COMPONENT_SERVER}__${COMPONENT_TOOL}`;

/** `AgentRuntimeComponentLimits` in CrowCore, and the caps in schema.json. Lengths count code points. */
export const COMPONENT_LIMITS = Object.freeze({
  maxKeyLength: 100,
  maxTitleLength: 120,
  maxRows: 50,
  maxRowIdLength: 100,
  maxRowTextLength: 300,
  maxButtons: 4,
  maxButtonLabelLength: 40,
  maxButtonMessageLength: 2000,
});

/**
 * The whole spec as crowd writes it (compact JSON, `/` escaped), in bytes:
 * the sidecar's own cap, so a `component` item always fits a frame
 * (runtime-events.mjs keeps a tool item under 896 KiB). A spec at every
 * field's cap in plain text fits; one full of 4-byte characters may not.
 */
export const COMPONENT_MAX_BYTES = 512 * 1024;

/** A row's status chip: `AgentComponentStatus`. */
export const COMPONENT_STATUSES = Object.freeze(['ok', 'warn', 'error', 'info', 'running']);

/** What Claude reads about the tool. */
export const COMPONENT_TOOL_DESCRIPTION = [
  'Show the operator a component in Crow\'s session view: a title, rows (each with an optional status chip and up',
  'to 4 buttons) and up to 4 buttons below the rows. Pressing a button sends its `message` to you as the',
  'operator\'s next message, exactly as if they had typed it, so write each message as a complete instruction',
  '("Hold PR #1234 in the CI queue", not "hold"). Use it when the operator has to pick among items or act on a',
  'list. To update a component you showed, call this again with the same `key`: the view replaces the older',
  'one. Every string is plain text (no markdown or HTML). Returns at once; it does not wait for a click.',
].join(' ');

/** Appended to the system prompt when the server is registered. */
export const COMPONENT_PROMPT = [
  '# Components in Crow\'s session view',
  '',
  `The operator reads this session in Crow's session view. When they have to pick among items or act on a list (PRs, files, options), show it with the ${COMPONENT_TOOL_NAME} tool instead of asking them to type a choice: each button sends its message back to you as their next message. When you update a component you showed, keep its key the same, so the view replaces it instead of adding another.`,
].join('\n');

const ROOT_FIELDS = ['key', 'title', 'rows', 'buttons'];
const ROW_FIELDS = ['id', 'text', 'status', 'buttons'];
const BUTTON_FIELDS = ['label', 'message'];

function isRecord(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }

/** Code points, the unit schema.json's maxLength counts. */
function length(s) {
  let n = 0;
  for (const _ of s) n += 1; // eslint-disable-line no-unused-vars
  return n;
}

class ComponentError extends Error {}

function fail(message) { throw new ComponentError(message); }

function unknownFields(value, known, path) {
  for (const k of Object.keys(value)) {
    if (!known.includes(k)) fail(`${path ? `${path}.` : ''}${k} is not a field of ${path ? 'this' : 'a component'}`);
  }
}

function text(value, path, max) {
  if (value === undefined) fail(`${path} is required`);
  if (typeof value !== 'string') fail(`${path} must be text`);
  if (!/\S/.test(value)) fail(`${path} must not be blank`);
  if (length(value) > max) fail(`${path} is longer than ${max} characters`);
  return value;
}

function list(value, path, max, what) {
  if (!Array.isArray(value)) fail(`${path} must be a list`);
  if (value.length > max) fail(`${path} has more than ${max} ${what}`);
  return value;
}

function buttons(value, path) {
  if (value === undefined) return undefined;
  const out = list(value, path, COMPONENT_LIMITS.maxButtons, 'buttons').map((b, i) => {
    const at = `${path}[${i}]`;
    if (!isRecord(b)) fail(`${at} must be an object`);
    unknownFields(b, BUTTON_FIELDS, at);
    return {
      label: text(b.label, `${at}.label`, COMPONENT_LIMITS.maxButtonLabelLength),
      message: text(b.message, `${at}.message`, COMPONENT_LIMITS.maxButtonMessageLength),
    };
  });
  return out.length ? out : undefined;
}

/**
 * Check a `show_component` input against the contract's caps. Returns
 * `{component}`, the spec as the `component` item holds it (every field it
 * knows, `rows` always a list, empty button lists left out), or `{error}`,
 * one line naming the field (`rows[3].text is longer than 300 characters`).
 * Unknown fields are errors at every level, so a typo never goes unseen.
 */
export function checkComponent(input) {
  try {
    if (!isRecord(input)) fail('the component must be an object');
    unknownFields(input, ROOT_FIELDS, '');
    const component = {
      key: text(input.key, 'key', COMPONENT_LIMITS.maxKeyLength),
      title: text(input.title, 'title', COMPONENT_LIMITS.maxTitleLength),
      rows: [],
    };
    const seen = new Map();
    const rows = input.rows === undefined ? [] : list(input.rows, 'rows', COMPONENT_LIMITS.maxRows, 'rows');
    rows.forEach((r, i) => {
      const at = `rows[${i}]`;
      if (!isRecord(r)) fail(`${at} must be an object`);
      unknownFields(r, ROW_FIELDS, at);
      const row = {
        id: text(r.id, `${at}.id`, COMPONENT_LIMITS.maxRowIdLength),
        text: text(r.text, `${at}.text`, COMPONENT_LIMITS.maxRowTextLength),
      };
      if (seen.has(row.id)) fail(`${at}.id repeats rows[${seen.get(row.id)}].id (${JSON.stringify(row.id)})`);
      seen.set(row.id, i);
      if (r.status !== undefined) {
        if (!COMPONENT_STATUSES.includes(r.status)) fail(`${at}.status must be one of ${COMPONENT_STATUSES.join(', ')}`);
        row.status = r.status;
      }
      const rowButtons = buttons(r.buttons, `${at}.buttons`);
      if (rowButtons) row.buttons = rowButtons;
      component.rows.push(row);
    });
    const own = buttons(input.buttons, 'buttons');
    if (own) component.buttons = own;
    const json = JSON.stringify(component);
    const bytes = Buffer.byteLength(json, 'utf8') + json.split('/').length - 1;
    if (bytes > COMPONENT_MAX_BYTES) {
      fail(`the component is ${Math.ceil(bytes / 1024)} KiB as JSON, over ${COMPONENT_MAX_BYTES / 1024} KiB: shorten its text or messages`);
    }
    return { component };
  } catch (e) {
    if (e instanceof ComponentError) return { error: e.message };
    throw e;
  }
}

/** The tool's answer: `{shown: true}`, or a tool error naming the field. */
export function showComponentResult(input) {
  const checked = checkComponent(input);
  if (checked.error) {
    return { isError: true, content: [{ type: 'text', text: `The component was not shown: ${checked.error}.` }] };
  }
  return { content: [{ type: 'text', text: JSON.stringify({ shown: true }) }] };
}

/**
 * The tool's input schema, with the same caps as `checkComponent`, for
 * Claude (as JSON Schema) and for the MCP layer, which checks it before the
 * handler runs. Strict at every level, so an unknown field is an error there
 * too. `z` is zod 4. Its `max` counts UTF-16 units, not code points, so text
 * full of emoji can be refused here a little short of the cap: stricter than
 * the contract, never looser.
 */
export function componentInputSchema(z) {
  const L = COMPONENT_LIMITS;
  const words = (max) => z.string().min(1).max(max).regex(/\S/, 'must not be blank');
  const button = z.strictObject({
    label: words(L.maxButtonLabelLength).describe('The button\'s text, a short verb: "Hold", "Release".'),
    message: words(L.maxButtonMessageLength).describe(
      'Sent to you as the operator\'s next message when they press the button: a complete instruction.'),
  });
  const row = z.strictObject({
    id: words(L.maxRowIdLength).describe('Unique within the component, and stable across updates.'),
    text: words(L.maxRowTextLength).describe('The row, as plain text.'),
    status: z.enum(COMPONENT_STATUSES).optional().describe('A status chip beside the row.'),
    buttons: z.array(button).max(L.maxButtons).optional().describe('Buttons for this row.'),
  });
  return z.strictObject({
    key: words(L.maxKeyLength).describe('A stable id: a newer component with the same key replaces this one.'),
    title: words(L.maxTitleLength).describe('The component\'s title.'),
    rows: z.array(row).max(L.maxRows).optional().describe('The rows, in order.'),
    buttons: z.array(button).max(L.maxButtons).optional().describe('Buttons for the whole component, below its rows.'),
  }).superRefine((value, ctx) => {
    const seen = new Map();
    (value.rows || []).forEach((r, i) => {
      if (seen.has(r.id)) {
        ctx.addIssue({ code: 'custom', path: ['rows', i, 'id'], message: `repeats rows[${seen.get(r.id)}].id` });
      } else seen.set(r.id, i);
    });
  });
}

/** The `show_component` tool, built with the SDK's `tool()`. */
export function componentTool({ tool, z }) {
  return tool(COMPONENT_TOOL, COMPONENT_TOOL_DESCRIPTION, componentInputSchema(z),
    async (args) => showComponentResult(args), {
      annotations: {
        title: 'Show a component', readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false,
      },
      alwaysLoad: true,
    });
}

/**
 * What the bridge needs to give a query the `crow` server: `createServer()`
 * makes a new one (an MCP server connects to one query at a time). Pass the
 * SDK's `createSdkMcpServer` and `tool`, and zod.
 */
export function componentServerFactory({ createSdkMcpServer, tool, z }) {
  return {
    createServer: () => createSdkMcpServer({
      name: COMPONENT_SERVER, version: '1.0.0', tools: [componentTool({ tool, z })], alwaysLoad: true,
    }),
  };
}

function appendSystemPrompt(systemPrompt, text) {
  if (typeof systemPrompt === 'string') return systemPrompt ? `${systemPrompt}\n\n${text}` : text;
  if (isRecord(systemPrompt) && systemPrompt.type === 'preset') {
    const append = typeof systemPrompt.append === 'string' && systemPrompt.append ? `${systemPrompt.append}\n\n${text}` : text;
    return { ...systemPrompt, append };
  }
  if (systemPrompt === undefined) return { type: 'preset', preset: 'claude_code', append: text };
  return systemPrompt; // a shape this file doesn't know: left alone
}

/**
 * The `query()` options with the `crow` server added beside the session's
 * own MCP servers (the settings' servers still load: no `strictMcpConfig`),
 * its tool pre-approved, and the system prompt's paragraph about it.
 * `allowedTools` only pre-approves; it never narrows the tools Claude has.
 */
export function withComponentServer(options, server) {
  const allowed = Array.isArray(options.allowedTools) ? options.allowedTools : [];
  return {
    ...options,
    mcpServers: { ...(isRecord(options.mcpServers) ? options.mcpServers : {}), [COMPONENT_SERVER]: server },
    allowedTools: allowed.includes(COMPONENT_TOOL_NAME) ? allowed.slice() : [...allowed, COMPONENT_TOOL_NAME],
    systemPrompt: appendSystemPrompt(options.systemPrompt, COMPONENT_PROMPT),
  };
}
