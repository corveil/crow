// The plugin Crow loads into its own `opencode serve` (crow#2036), as source
// text. OpenCode loads plugins from a folder, into its own process, so the
// runner writes this to Crow's OpenCode folder (opencode-server.mjs
// `ensureOpencodeFiles`). It holds no secret and reads none.
//
// What only code inside OpenCode's process can do:
//
// - **Hide the server's own settings from what the agent runs.** OpenCode
//   starts commands, subagents' commands and MCP servers with its own
//   `process.env`. OpenCode reads what it needs of it at launch, so the plugin
//   deletes Crow's names from it as it loads. OpenCode loads a folder's plugins
//   in the same batch that registers its MCP servers and starts those after the
//   batch, so none starts before this ran. Each command's environment is
//   stripped again as it is built.
// - **Keep a user's own `deny` rules.** A session's rules (Crow's permission
//   mode) are read after its agent's, so they would override them; and a
//   subagent inherits the session's, so a read-only one could edit. What the
//   agent's own rules deny stays denied.
// - **Hold a gateway session to the gateway.** Config policies aren't enough: a
//   project's or a user's config outranks the one Crow passes. Every model
//   request of a session (its turns, its subagents', titles, compaction) goes
//   through `model.request`, which refuses any provider but the gateway's and
//   sets the address to the runner's relay.
// - **Take away tools a permission rule can't name.** `opencode_worktree_remove`,
//   and `opencode_worktree_create` since 2.7.0, ask under the `edit` permission,
//   so accepting edits would let the agent delete a worktree, Crow's own
//   included, or make one Crow doesn't know about.
// - **Keep a reviewed clone's nested instructions out** (crow#2039). OpenCode
//   adds the AGENTS.md or CLAUDE.md beside a file the agent reads to the
//   conversation, also with project config off, and no setting stops it. What
//   it added carries the files' paths, so a review's requests leave it out.
//   (A compaction would keep it as text: opencode-bridge.mjs `REVIEW_CONFIG`.)

/** The plugin's id, as `GET /api/plugin` lists it. */
export const CROW_PLUGIN_ID = 'crow.runtime';
/** The variable that carries its settings: JSON, `{hide, restore, provider, base_url, tools, review}`. */
export const CROW_PLUGIN_ENV = 'CROW_OPENCODE_RUNTIME';

export const CROW_PLUGIN_SOURCE = `// Written by Crow (packages: CrowDaemon agent-runtime, opencode-plugin.mjs). Changes are overwritten.
const KEY = Symbol.for('crow.opencode.runtime');

// Read once per process: a second folder loads this again, when the variable is already gone.
function settings() {
  if (globalThis[KEY]) return globalThis[KEY];
  const raw = process.env.${CROW_PLUGIN_ENV};
  if (!raw) throw new Error('${CROW_PLUGIN_ENV} is not set: this plugin only runs in a server Crow started');
  const s = JSON.parse(raw);
  s.hide = new Set([...(s.hide || []), '${CROW_PLUGIN_ENV}']);
  s.tools = new Set(s.tools || []);
  globalThis[KEY] = s;
  return s;
}

function clean(env, s) {
  for (const name of s.hide) delete env[name];
  for (const [name, value] of Object.entries(s.restore || {})) {
    if (typeof value === 'string') env[name] = value;
    else delete env[name];
  }
}

// OpenCode's own wildcard: '*' is anything, '?' one character, and a trailing ' *' may be absent.
export function matches(value, pattern, ignoreCase = process.platform === 'win32') {
  let re = pattern.replaceAll('\\\\', '/').replace(/[.+^\${}()|[\\]\\\\]/g, '\\\\$&').replace(/\\*/g, '.*').replace(/\\?/g, '.');
  if (re.endsWith(' .*')) re = re.slice(0, -3) + '( .*)?';
  return new RegExp('^' + re + '$', ignoreCase ? 'si' : 's').test(value.replaceAll('\\\\', '/'));
}

// Whether the agent's own rules deny any of these: the last rule that matches decides.
// File paths ignore case where the disk does, as in OpenCode.
export function denied(rules, action, resources) {
  const ignoreCase = ['external_directory', 'read', 'edit'].includes(action) && ['darwin', 'win32'].includes(process.platform);
  return (resources.length ? resources : ['*']).some((resource) => {
    const rule = rules.findLast((r) => matches(action, r.action) && matches(resource, r.resource, ignoreCase || undefined));
    return !!rule && rule.effect === 'deny';
  });
}

function onlyGateway(s, event) {
  if (event.model.providerID === s.provider) return;
  throw new Error('Crow blocked this model request: this session runs through its workspace\\'s gateway, and '
    + event.model.providerID + '/' + event.model.id + ' is not one of the gateway\\'s models.');
}

export default {
  id: '${CROW_PLUGIN_ID}',
  async setup(ctx) {
    const s = settings();
    clean(process.env, s);
    await ctx.shell.hook('create.before', (event) => clean(event.env, s));
    await ctx.permission.hook('evaluate', async (event) => {
      if (event.effect === 'deny' || !event.agent) return;
      const listed = await ctx.agent.list();
      const agents = Array.isArray(listed) ? listed : (listed && listed.data) || [];
      const agent = agents.find((a) => a.id === event.agent);
      if (!agent || !denied(agent.permissions || [], event.action, event.resources)) return;
      event.effect = 'deny';
      event.message = 'The ' + agent.id + ' agent\\'s own rules deny this.';
    });
    await ctx.tool.transform((tools) => { for (const id of s.tools) tools.remove(id); });
    await ctx.tool.hook('execute.before', (event) => {
      if (s.tools.has(event.tool)) throw new Error('Crow doesn\\'t offer ' + event.tool + ' in its sessions.');
    });
    if (s.review) {
      const own = (m) => !(m.metadata && m.metadata.instruction);
      for (const name of ['context', 'compaction', 'generate', 'title']) {
        await ctx.session.hook(name, (event) => { event.messages = event.messages.filter(own); });
      }
    }
    if (!s.provider) return;
    await ctx.session.hook('model.request', (event) => {
      onlyGateway(s, event);
      event.baseURL = s.base_url;
    });
    await ctx.session.hook('experimental.ws.handshake', (event) => {
      throw new Error('Crow blocked a WebSocket model request: the gateway takes HTTP only (' + event.model.providerID + ').');
    });
  },
};
`;
