#!/usr/bin/env node
// Write the Grok Build runner goldens (crow#2042).
//
//   node scripts/write-grok-runner-goldens.mjs
//
// Plays the recordings GROK_GOLDENS names (fixtures/acp/harness.mjs) through
// the ACP bridge with Grok Build's profile, and writes the contract events it
// emitted to Packages/CrowCore/Tests/CrowCoreTests/Fixtures/AgentRuntime/
// grok-*.json, where grok-profile.test.mjs and the Swift contract tests read
// them. Read the diff: a golden is what crowd is promised.
// It refuses to write an event that fails schema.json.

import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { GROK_GOLDENS, playRecording } from '../fixtures/acp/harness.mjs';
import { CONTRACT_FIXTURES, schemaErrors } from '../fixtures/harness.mjs';
import { grokProfile } from '../grok-profile.mjs';

for (const [name, recording] of Object.entries(GROK_GOLDENS)) {
  const { events } = await playRecording(recording, { profile: grokProfile });
  for (const event of events) {
    const errors = schemaErrors(event);
    if (errors) throw new Error(`${name}: ${event.type} fails schema.json: ${JSON.stringify(errors)}`);
  }
  const file = fileURLToPath(new URL(`${name}.json`, CONTRACT_FIXTURES));
  writeFileSync(file, `${JSON.stringify(events, null, 2)}\n`);
  console.log(`${name}: ${events.length} events → ${file}`);
}
