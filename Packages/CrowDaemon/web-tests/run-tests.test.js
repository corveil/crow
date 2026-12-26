'use strict';
// run-tests.js itself: a failing file must fail the run, or every other test
// here stops counting. Runs the real runner from a temp folder of tiny tests.
// That folder has no node_modules, so it also covers the unbundled fallback.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

let pass = 0, fail = 0;
const check = (name, ok) => { if (ok) { pass++; console.log('  ✓ ' + name); } else { fail++; console.log('  ✗ ' + name); } };

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'crow-run-tests-'));
const write = (name, source) => fs.writeFileSync(path.join(dir, name), source);
const BIG = 300000;

function run(args = [], env = {}) {
  const r = spawnSync(process.execPath, [path.join(dir, 'run-tests.js'), ...args],
    { encoding: 'utf8', env: { ...process.env, CROW_WEB_TEST_JOBS: '2', ...env } });
  return { code: r.status, out: r.stdout + r.stderr };
}

try {
  for (const f of ['run-tests.js', 'jsdom-bundle.js']) fs.copyFileSync(path.join(__dirname, f), path.join(dir, f));
  write('good.test.js', 'console.log("good says hi")');
  write('fine.test.js', 'console.log("fine says hi")');

  let r = run();
  check('all passing: exit 0', r.code === 0);
  check('one line per passing file, without its output', /^ok {3}good \(/m.test(r.out) && /^ok {3}fine \(/m.test(r.out) && !r.out.includes('says hi'));
  check('no bundle: it says so and the tests still run', r.out.startsWith('Could not bundle jsdom') && r.out.includes('All 2 web test files passed'));

  write('bad.test.js', `console.log("bad starts"); console.error("bad stderr"); console.log("x".repeat(${BIG}) + "bad ends"); process.exit(1)`);
  write('throws.test.js', 'throw new Error("thrown here")');
  write('killed.test.js', 'process.kill(process.pid, "SIGKILL")');
  r = run();
  check('a failing file: exit 1', r.code === 1);
  check('the summary names every failure', /3 of 5 web test files failed: (?=.*\bbad\b)(?=.*\bthrows\b)(?=.*\bkilled\b)/.test(r.out));
  check('a crash and a signal are failures', r.out.includes('thrown here') && r.out.includes('killed.test.js failed (killed by SIGKILL)'));
  check('failing output is whole, stderr too', r.out.includes('bad starts\nbad stderr\n' + 'x'.repeat(BIG) + 'bad ends'));
  check('failing output comes after every passing line', r.out.lastIndexOf('\nok ') < r.out.indexOf('====='));

  r = run(['good', './fine.test.js']);
  check('named files only, by name or path', r.code === 0 && r.out.includes('All 2 web test files passed'));
  r = run(['bad'], { CROW_WEB_TEST_JOBS: '1' });
  check('a named failing file: exit 1', r.code === 1 && r.out.includes('1 of 1'));
  r = run(['good', 'typo']);
  check('an unknown name: exit 2, nothing run', r.code === 2 && r.out.includes('No such web test: typo') && !/^ok/m.test(r.out));
  check('a bad CROW_WEB_TEST_JOBS: exit 2', run([], { CROW_WEB_TEST_JOBS: '0' }).code === 2);
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);
