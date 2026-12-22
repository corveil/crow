#!/usr/bin/env node
// Write the Codex runner goldens (crow#1870).
//
//   node scripts/write-codex-runner-goldens.mjs [<scenario> ...]
//
// Plays each runner transcript in fixtures/codex/runner/ through the Codex
// bridge (fixtures/codex/runner-harness.mjs) and writes the contract events
// it emitted to Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/
// codex-<scenario>.json, where codex-runner.test.mjs and the Swift contract
// tests read them. Run it after recording or editing a runner transcript, then
// read the diff: a golden is what crowd is promised, so a change to one is a
// change to the contract. It refuses to write an event that fails schema.json.

import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { RUNNER_SCENARIOS, playRunnerTranscript } from '../fixtures/codex/runner-harness.mjs';
import { CONTRACT_FIXTURES, schemaErrors } from '../fixtures/harness.mjs';

const names = process.argv.slice(2);
for (const name of names) {
  if (!RUNNER_SCENARIOS.includes(name)) {
    console.error(`no runner transcript fixtures/codex/runner/${name}.ndjson`);
    process.exit(2);
  }
}

for (const name of names.length ? names : RUNNER_SCENARIOS) {
  const { events, fatal } = await playRunnerTranscript(name);
  if (fatal.length) throw new Error(`${name}: the session ended: ${fatal.join('; ')}`);
  for (const event of events) {
    const errors = schemaErrors(event);
    if (errors) throw new Error(`${name}: ${event.type} fails schema.json: ${JSON.stringify(errors)}`);
  }
  const file = fileURLToPath(new URL(`codex-${name}.json`, CONTRACT_FIXTURES));
  writeFileSync(file, `${JSON.stringify(events, null, 2)}\n`);
  console.log(`${name}: ${events.length} events → ${file}`);
}
