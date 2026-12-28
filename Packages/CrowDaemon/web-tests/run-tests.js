#!/usr/bin/env node
'use strict';
// Runs the web tests: every *.test.js in this folder, each in its own node
// process, several at a time. `npm test` and `npm run test:ci` both run this.
//
//   npm test                      every test file
//   npm test board epics          only board.test.js and epics.test.js
//   CROW_WEB_TEST_JOBS=1 npm test one at a time (default: half the CPUs)
//
// Prints one line per passing file, then the full output of each failing one,
// then a summary. Exits 1 if any file failed, 2 if it was called wrongly.
const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { ENV, ensureBundle } = require('./jsdom-bundle');

const SUFFIX = '.test.js';

function die(message) {
  console.error(message);
  process.exit(2);
}

// Test names ("board"), from the arguments or from the folder.
function pickTests(args) {
  const all = fs.readdirSync(__dirname).filter((f) => f.endsWith(SUFFIX)).map((f) => f.slice(0, -SUFFIX.length)).sort();
  if (!all.length) die(`No *${SUFFIX} files in ${__dirname}`);
  if (!args.length) return all;
  const named = [...new Set(args.map((arg) => path.basename(arg).replace(/(\.test)?\.js$/, '')))];
  const unknown = named.filter((name) => !all.includes(name));
  if (unknown.length) die(`No such web test: ${unknown.join(', ')}`);
  return named;
}

function pickJobs() {
  const value = process.env.CROW_WEB_TEST_JOBS;
  if (!value) return Math.max(1, Math.floor(os.cpus().length / 2));
  if (!/^[1-9]\d*$/.test(value)) die(`CROW_WEB_TEST_JOBS must be a whole number of 1 or more, not "${value}"`);
  return Number(value);
}

const seconds = (since) => `${((Date.now() - since) / 1000).toFixed(1)} s`;

async function main() {
  const tests = pickTests(process.argv.slice(2));
  const jobs = Math.min(pickJobs(), tests.length);
  const started = Date.now();

  let nodeArgs = [];
  const env = { ...process.env };
  delete env[ENV];
  try {
    env[ENV] = await ensureBundle();
    nodeArgs = ['--require', path.join(__dirname, 'jsdom-bundle.js')];
  } catch (err) {
    console.log(`Could not bundle jsdom, so using it unbundled, which is slower. Try npm ci. (${String(err.message).split('\n')[0]})`);
  }

  // Each test writes to a file, not a pipe: a test that ends in process.exit()
  // can lose what is still in a pipe.
  const logs = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-web-tests-'));
  process.on('exit', () => fs.rmSync(logs, { recursive: true, force: true }));
  const logOf = (name) => path.join(logs, `${name}.log`);
  const running = new Map();

  for (const signal of ['SIGINT', 'SIGTERM']) {
    process.on(signal, () => {
      console.log(`\nStopped by ${signal} while running: ${[...running.keys()].join(', ')}`);
      for (const child of running.values()) child.kill('SIGKILL');
      process.exit(signal === 'SIGINT' ? 130 : 143);
    });
  }

  // Resolves to null when the test passed, else to why it failed.
  function runOne(name) {
    return new Promise((resolve) => {
      const log = fs.openSync(logOf(name), 'w');
      const child = spawn(process.execPath, [...nodeArgs, `${name}${SUFFIX}`], { cwd: __dirname, env, stdio: ['ignore', log, log] });
      fs.closeSync(log);
      running.set(name, child);
      const done = (why) => { running.delete(name); resolve(why); };
      child.on('error', (err) => done(err.message));
      child.on('close', (code, signal) => done(code === 0 ? null : signal ? `killed by ${signal}` : `exit ${code}`));
    });
  }

  const failures = [];
  const queue = [...tests];
  async function worker() {
    for (let name; (name = queue.shift());) {
      const since = Date.now();
      const why = await runOne(name);
      if (why) failures.push({ name, why });
      console.log(`${why ? 'FAIL' : 'ok  '} ${name} (${seconds(since)})`);
    }
  }
  await Promise.all(Array.from({ length: jobs }, worker));

  for (const { name, why } of failures) {
    console.log(`\n===== ${name}${SUFFIX} failed (${why}) =====`);
    console.log(fs.readFileSync(logOf(name), 'utf8').trimEnd());
  }
  const took = `${seconds(started)}, ${jobs} at a time`;
  if (failures.length) {
    console.log(`\n${failures.length} of ${tests.length} web test files failed: ${failures.map((f) => f.name).join(', ')} (${took})`);
    process.exitCode = 1;
  } else {
    console.log(`\nAll ${tests.length} web test files passed (${took})`);
  }
}

main().catch((err) => { console.error(err); process.exit(1); });
