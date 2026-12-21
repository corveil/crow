// How a detached runner (runner.mjs, crow#1618) runs its `claude`, and the
// Codex client (codex-app-server.mjs, crow#1869) its `codex app-server`.
//
// The SDK starts Claude Code through the runner's `spawnClaudeCodeProcess`,
// which lands here. Nothing below is Claude's own: `spawnProcessGroup` runs any
// command, and `spawnClaudeGroup` is its older name. Three rules:
//
// 1. `claude` gets its own process group, so the runner can stop it and the
//    MCP servers and tools it started with one signal (`killGroup`).
// 2. `claude` never outlives its runner. A small `/bin/sh` watcher in the same
//    group blocks reading fd 3, a pipe whose write end only the runner holds.
//    When the runner exits or crashes, the kernel closes that end, the read
//    returns, and the watcher sends the group SIGTERM, then SIGKILL 5 s later.
//    The watcher ignores SIGTERM itself so it lives to send the SIGKILL.
//    crowd going away does nothing to the pipe: the runner holds it, not crowd.
// 3. When `claude` exits, the group gets SIGKILL, and anything it started
//    outside the group (a `setsid` daemon, a `nohup … &`) is found and killed
//    too (`createDescendantTracker`).

import { execFile, spawn as nodeSpawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { readFile } from 'node:fs/promises';

/** Set in each `claude`'s environment; descendants inherit it, which is how a
 *  process that left the tree is still recognised as this CLI's. */
export const CLI_MARKER_ENV = 'CROW_RUNNER_CLI';

/**
 * argv: `sh -c SCRIPT <label> <cwd> <command> <args…>`. The watcher runs in
 * the background with fd 3; the CLI is exec'd with fd 3 closed, so only the
 * watcher (and the runner's end) hold the pipe.
 */
export const GROUP_WATCH_SCRIPT = [
  "{ trap '' TERM; read -r _ <&3; kill -TERM 0; sleep 5; kill -KILL 0; } </dev/null >/dev/null 2>&1 &",
  'cd -P -- "$1" || exit 125',
  'shift',
  'exec "$@" 3<&-',
].join('\n');

/** Signal a whole process group. False when it is already gone. */
export function killGroup(pid, signal, kill = process.kill.bind(process)) {
  if (!Number.isInteger(pid) || pid <= 1) return false;
  try {
    kill(-pid, signal);
    return true;
  } catch (_) {
    return false;
  }
}

/**
 * Spawn one command (`claude`, `codex app-server`) in its own group under the
 * watcher. Returns the child, which satisfies the SDK's `SpawnedProcess`, plus
 * the marker it carries.
 *
 * @param {object} spawnOptions  The SDK's `{command, args, cwd, env, signal}`.
 * @param {object} [hooks]
 * @param {(text: string) => void} [hooks.onStderr]  Every stderr chunk. The SDK
 *   does not read stderr from a custom spawn, so it is drained here.
 * @param {(code: number|null, signal: string|null) => void} [hooks.onExit]
 * @param {string} [hooks.label]  The watcher shell's `$0`, which `ps` shows.
 * @param {Function} [hooks.spawn]  `child_process.spawn`, injected in tests.
 */
export function spawnProcessGroup(spawnOptions, hooks = {}) {
  const { onStderr = () => {}, onExit = () => {}, label = 'crow-claude', spawn = nodeSpawn } = hooks;
  const cwd = spawnOptions.cwd || '.';
  const marker = randomUUID();
  const env = Object.assign({}, spawnOptions.env, { [CLI_MARKER_ENV]: marker });
  const child = spawn('/bin/sh', [
    '-c', GROUP_WATCH_SCRIPT, label,
    // `./` keeps a relative cwd from being looked up through CDPATH.
    cwd.startsWith('/') ? cwd : './' + cwd,
    spawnOptions.command, ...(spawnOptions.args || []),
  ], {
    env,
    signal: spawnOptions.signal,
    // fd 3 is the watcher's pipe. The runner never writes to it.
    stdio: ['pipe', 'pipe', 'pipe', 'pipe'],
    detached: true,
  });
  if (child.stderr) child.stderr.setEncoding('utf8').on('data', onStderr);
  // The SDK's abort can race the exit; an unhandled 'error' would crash the runner.
  child.on('error', () => {});
  child.once('exit', (code, signal) => {
    // Whatever is left in the group: the watcher, MCP servers, tool processes.
    killGroup(child.pid, 'SIGKILL');
    onExit(code, signal);
  });
  return { child, marker };
}

/** The runner's name for `spawnProcessGroup`, from when it ran only `claude`. */
export const spawnClaudeGroup = spawnProcessGroup;

// --- Descendants that left the group -------------------------------------

/**
 * Parse `ps -A -o pid=,ppid=,pgid=,lstart=` run with LC_ALL=C and TZ=UTC:
 * `  123   1   123 Tue Dec  8 19:20:01 2026`. Start is seconds since the epoch.
 */
export function parseProcessTable(text) {
  const rows = [];
  for (const line of String(text).split('\n')) {
    const parts = line.trim().split(/\s+/);
    if (parts.length < 8) continue;
    const [pid, ppid, pgid] = parts.slice(0, 3).map(Number);
    const start = Date.parse(parts.slice(3).join(' ') + ' GMT');
    if (![pid, ppid, pgid].every(Number.isInteger) || Number.isNaN(start)) continue;
    rows.push({ pid, ppid, pgid, start: Math.floor(start / 1000) });
  }
  return rows;
}

/** The process table, or [] when `ps` fails (a failed read changes nothing). */
export function readProcessTable() {
  return new Promise((resolve) => {
    execFile('ps', ['-A', '-o', 'pid=,ppid=,pgid=,lstart='], {
      env: Object.assign({}, process.env, { LC_ALL: 'C', TZ: 'UTC' }),
      timeout: 5000,
      maxBuffer: 8 * 1024 * 1024,
    }, (err, stdout) => resolve(err ? [] : parseProcessTable(stdout)));
  });
}

/** Which of `pids` carry `NAME=value` in their environment. */
export async function readMarkedPids(pids, marker) {
  if (!pids.length) return [];
  if (process.platform === 'linux') {
    const found = [];
    for (const pid of pids) {
      try {
        const environ = await readFile(`/proc/${pid}/environ`, 'utf8');
        if (environ.split('\0').includes(marker)) found.push(pid);
      } catch (_) { /* gone, or not ours to read */ }
    }
    return found;
  }
  // macOS: `ps -E` appends each process's environment to its command line.
  return new Promise((resolve) => {
    execFile('ps', ['-E', '-ww', '-o', 'pid=,command=', '-p', pids.join(',')], {
      timeout: 5000, maxBuffer: 8 * 1024 * 1024,
    }, (err, stdout) => {
      if (err && !stdout) return resolve([]);
      const found = [];
      for (const line of String(stdout).split('\n')) {
        const words = line.trim().split(/\s+/);
        if (words.includes(marker)) found.push(Number(words[0]));
      }
      resolve(found);
    });
  });
}

/** Every process below `roots` in the table. */
export function descendantsOf(rows, roots) {
  const children = new Map();
  for (const row of rows) {
    if (!children.has(row.ppid)) children.set(row.ppid, []);
    children.get(row.ppid).push(row);
  }
  const seen = new Set(roots);
  const stack = [...roots];
  const found = [];
  while (stack.length) {
    for (const child of children.get(stack.pop()) || []) {
      if (seen.has(child.pid)) continue;
      seen.add(child.pid);
      found.push(child);
      stack.push(child.pid);
    }
  }
  return found;
}

function killRow(row) {
  // A process that leads its own group takes what it started with it.
  try {
    if (row.pgid === row.pid) process.kill(-row.pid, 'SIGKILL');
    else process.kill(row.pid, 'SIGKILL');
  } catch (_) { /* already gone */ }
}

/**
 * What one `claude` started. `poll()` while it works records its descendants
 * (pid and start time, so a reused pid is never mistaken for one). `cleanup()`
 * after it exits kills what is still the same process, plus anything that
 * started since the CLI and carries its marker.
 */
export function createDescendantTracker(cliPid, marker, deps = {}) {
  const {
    readTable = readProcessTable, readMarked = readMarkedPids, kill = killRow, selfPid = process.pid,
  } = deps;
  const tracked = new Map();
  let cliStart = null;

  function record(rows, cliAlive) {
    if (!rows.length) return; // a failed read: keep what we knew
    const byPid = new Map(rows.map((r) => [r.pid, r]));
    if (cliAlive && cliStart == null && byPid.has(cliPid)) cliStart = byPid.get(cliPid).start;
    const roots = cliAlive ? [cliPid] : [];
    for (const [pid, row] of tracked) {
      const now = byPid.get(pid);
      if (now && now.start === row.start) roots.push(pid);
      else tracked.delete(pid);
    }
    for (const row of descendantsOf(rows, roots)) tracked.set(row.pid, row);
  }

  return {
    get tracked() { return [...tracked.values()]; },
    async poll() { record(await readTable(), true); },
    /** Kill what the exited CLI left behind. Returns the pids it killed. */
    async cleanup() {
      const rows = await readTable();
      record(rows, false);
      const victims = new Map(tracked);
      if (cliStart != null && marker) {
        const since = rows.filter((r) => r.pid !== cliPid && r.pid !== selfPid
          && !victims.has(r.pid) && r.start >= cliStart);
        const marked = new Set(await readMarked(since.map((r) => r.pid), `${CLI_MARKER_ENV}=${marker}`));
        for (const row of since) if (marked.has(row.pid)) victims.set(row.pid, row);
      }
      victims.delete(selfPid);
      for (const row of victims.values()) kill(row);
      tracked.clear();
      return [...victims.keys()];
    },
  };
}
