'use strict';
// One-file copy of jsdom for the test run.
//
// `require('jsdom')` opens about 690 files. On a Mac where a security scanner
// checks every file open, that costs each test file seconds of waiting, 84
// times over. run-tests.js bundles jsdom into one file with esbuild and
// preloads this module (`node --require`) into each test process, which points
// the test's own `require('jsdom')` at the bundle. The tests don't know:
// `node board.test.js` on its own still loads jsdom from node_modules.
const fs = require('fs');
const path = require('path');

const ENV = 'CROW_JSDOM_BUNDLE';
const MODULES = path.join(__dirname, 'node_modules');

// The bundle's name holds a digest of what goes into it: the lockfile, what npm
// says is really installed (`npm install` can lag the lockfile), and this file.
// A change to any of them is a new name, so a stale bundle is never loaded.
function bundlePath() {
  const hash = require('crypto').createHash('sha256');
  for (const file of [path.join(__dirname, 'package-lock.json'), path.join(MODULES, '.package-lock.json'), __filename]) {
    hash.update(fs.readFileSync(file)).update('\0');
  }
  return path.join(MODULES, '.cache', 'crow-jsdom', `jsdom-${hash.digest('hex').slice(0, 16)}.cjs`);
}

// jsdom finds its synchronous-XHR worker script next to itself; in a bundle
// that has to be the real file's path.
const xhrWorkerPath = {
  name: 'xhr-worker-path',
  setup(build) {
    build.onLoad({ filter: /[\\/]XMLHttpRequest-impl\.js$/ }, (args) => ({
      contents: fs.readFileSync(args.path, 'utf8').replace(
        'require.resolve("./xhr-sync-worker.js")',
        () => JSON.stringify(path.join(path.dirname(args.path), 'xhr-sync-worker.js'))),
      loader: 'js',
    }));
  },
};

// A bundle can build and still not work, e.g. after a jsdom upgrade that reads
// a file relative to its own folder. Better to find out here than in 84 tests.
function checkBundle(file) {
  const { JSDOM } = require(file);
  const { window } = new JSDOM('<p>x</p>', { runScripts: 'outside-only' });
  const display = window.getComputedStyle(window.document.querySelector('p')).display;
  const sum = window.eval('1 + 1');
  window.close();
  if (display !== 'block' || sum !== 2) throw new Error('the bundled jsdom does not behave like jsdom');
}

// The bundle's path, building it first if it isn't there. Throws if it can't.
async function ensureBundle() {
  const file = bundlePath();
  if (fs.existsSync(file)) return file;
  fs.mkdirSync(path.dirname(file), { recursive: true });
  // Two runs can build at once: each writes its own file, and the rename is
  // atomic, so nobody ever loads half a bundle.
  const temp = file.replace(/\.cjs$/, `.${process.pid}.tmp.cjs`);
  try {
    await require('esbuild').build({
      entryPoints: [require.resolve('jsdom')],
      outfile: temp,
      bundle: true,
      platform: 'node',
      external: ['canvas', 'bufferutil', 'utf-8-validate'], // optional, not installed
      logLevel: 'silent', // a failure is thrown, and run-tests.js reports it
      plugins: [xhrWorkerPath],
    });
    checkBundle(temp);
    fs.renameSync(temp, file);
  } finally {
    fs.rmSync(temp, { force: true });
  }
  return file;
}

// Preloaded into a test process: run-tests.js sets the variable there only.
if (process.env[ENV]) {
  const Module = require('module');
  const resolve = Module._resolveFilename;
  Module._resolveFilename = function (request, ...rest) {
    return request === 'jsdom' ? process.env[ENV] : resolve.call(this, request, ...rest);
  };
}

module.exports = { ENV, ensureBundle };
