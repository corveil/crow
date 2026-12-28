#!/usr/bin/env node
// Write the OpenCode runner goldens (crow#2036).
//
//   node scripts/write-opencode-runner-goldens.mjs [<scenario> ...]
//
// Plays each transcript in fixtures/opencode/runner/ through the OpenCode
// bridge (fixtures/opencode/replay.mjs) and writes the contract events it
// emitted to Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/
// opencode-<scenario>.json, where opencode-runner.test.mjs and the Swift
// contract tests read them. Read the diff: a golden is what crowd is promised.
// It refuses to write an event that fails schema.json.

import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { CONTRACT_FIXTURES, schemaErrors } from '../fixtures/harness.mjs';
import { RUNNER_SCENARIOS, playTranscript } from '../fixtures/opencode/replay.mjs';

const names = process.argv.slice(2);
for (const name of names) {
  if (!RUNNER_SCENARIOS.includes(name)) {
    console.error(`no transcript fixtures/opencode/runner/${name}.ndjson`);
    process.exit(2);
  }
}
for (const name of names.length ? names : RUNNER_SCENARIOS) {
  const { events, fatal } = await playTranscript(name);
  if (fatal.length) throw new Error(`${name}: the session ended: ${fatal.join('; ')}`);
  for (const event of events) {
    const errors = schemaErrors(event);
    if (errors) throw new Error(`${name}: ${event.type} fails schema.json: ${JSON.stringify(errors)}`);
  }
  const file = fileURLToPath(new URL(`opencode-${name}.json`, CONTRACT_FIXTURES));
  writeFileSync(file, `${JSON.stringify(events, null, 2)}\n`);
  console.log(`${name}: ${events.length} events → ${file}`);
}
