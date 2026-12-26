import { contractTests, createContractFixtures, createTestHost, runForTest } from 'cli-for-agents/testing';
import { cli } from './registry.mjs';

// The consumer states each query command's worst case. This command runs the cases
// itself, so it cannot be its own worst-case run and stays listed as unverified.
const fixtures = { ...createContractFixtures(cli), 'default-level-inline': async () => {
  const host = createTestHost();
  return { unverified: ['contracts'], runs: [{ command: 'inspect',
    text: await runForTest(cli, ['inspect'], { host, format: 'text' }), json: await runForTest(cli, ['inspect'], { host, format: 'json' }) }] };
} };
export default { run: async () => {
  const passed = [];
  for (const check of contractTests(cli, fixtures)) {
    await check.run();
    passed.push(check.name);
  }
  return { ok: true, data: { passed } };
} };
