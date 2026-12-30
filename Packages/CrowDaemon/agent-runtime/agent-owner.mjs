// Which process runs a session's conversation, kept in a file (crow#2044).
//
// For an agent that two processes on one conversation would damage
// (`oneProcess` in acp-profile.mjs). The bridge waits for a process it ended
// itself. This is for one a runner left behind when it crashed: the watcher
// ends it (claude-process.mjs), but the next runner can start before it has.
// The file holds a pid and that process's start time, so a pid the system
// gave to something else is never taken for the agent.

import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { readProcessTable } from './claude-process.mjs';

/** Longer than the watcher takes to end a process that ignores SIGTERM (5 s). */
export const OWNER_EXIT_WAIT_MS = 7_000;
const POLL_MS = 100;

function alive(pid) {
  try { process.kill(pid, 0); return true; } catch (e) { return !!e && e.code === 'EPERM'; }
}

/**
 * @param {object} options
 * @param {string}   options.file
 * @param {Function} [options.log]
 * @param {Function} [options.isAlive]    `(pid) => boolean`.
 * @param {Function} [options.readTable]  claude-process.mjs `readProcessTable`.
 */
export function createAgentOwner({ file, log = () => {}, isAlive = alive, readTable = readProcessTable, sleep = (ms) => new Promise((r) => { setTimeout(r, ms); }), now = Date.now }) {
  const startOf = async (pid) => { const row = (await readTable()).find((r) => r.pid === pid); return row ? row.start : null; };

  function read() {
    try {
      const o = JSON.parse(readFileSync(file, 'utf8'));
      return Number.isInteger(o.pid) && o.pid > 1 ? o : null;
    } catch (_) { return null; }
  }

  return {
    /** Wait for the process the file names. False: it still runs. */
    async gone({ timeoutMs = OWNER_EXIT_WAIT_MS } = {}) {
      const was = read();
      if (!was || !isAlive(was.pid)) return true;
      const start = await startOf(was.pid);
      // Without either time nobody can tell, and a process with that pid is there.
      if (start !== null && Number.isFinite(was.start) && start !== was.start) return true;
      log(`the agent's earlier process (pid ${was.pid}) is still running; waiting for it to end`);
      const until = now() + timeoutMs;
      while (isAlive(was.pid)) {
        if (now() >= until) return false;
        await sleep(POLL_MS);
      }
      return true;
    },
    /** This process has the conversation now. Written before the agent is given it. */
    async claim(pid) {
      const start = await startOf(pid);
      mkdirSync(dirname(file), { recursive: true });
      const tmp = `${file}.tmp`;
      writeFileSync(tmp, JSON.stringify({ pid, start }), { mode: 0o600 });
      renameSync(tmp, file);
    },
    /** It ended. A later process's claim stays. */
    release(pid) {
      const was = read();
      if (was && was.pid === pid) try { unlinkSync(file); } catch (_) { /* gone */ }
    },
  };
}
