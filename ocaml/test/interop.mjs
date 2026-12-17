// Optional differential check. The OCaml package and its Dune tests stand alone.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { bytes, commandsFor, defineErrors, invocation, mutation, recoveryFacts } from 'cli-for-agents'
import { createCli, decodeEnvelope, runCli } from 'cli-for-agents/runtime'

const peer = fileURLToPath(new URL('../_build/default/test/peer.exe', import.meta.url))
const family = commandsFor()({ errors: defineErrors({}), globalFlags: {} })
const base = { requires: 'none', args: [], flags: {}, description: 'Example.' }
const doctor = family.defineCommand({ ...base, path: 'status', summary: 'Inspect.', effects: 'read' }, {
  examples: [{ why: 'Inspect.' }],
  handler: async () => ({ default: { run: async () => ({ ok: true, data: { ready: true } }) } })
})
const save = family.defineCommand({ ...base, path: 'save', summary: 'Save.', effects: 'write',
  payload: { maxBytes: bytes(1024), validatePath: 'check', examples: [{ payload: {}, why: 'Empty.' }],
    textInput: { flag: 'text', field: 'body', description: 'Text.' } } }, {
  examples: [{ file: 'data', why: 'Save.' }],
  handler: async () => ({ default: mutation({
    decode: { '~standard': { version: 1, vendor: 'peer', validate: value => ({ value }) } },
    prepare: async ({ payload }) => ({ ok: true, preview: payload, value: null }),
    commit: async ({ prepared }) => ({
      effect: 'applied', recovery: recoveryFacts([{ kind: 'item', id: '1' }]),
      result: { ok: true, outcome: { state: 'saved', id: '1' }, data: prepared.payloadHash }
    })
  }) })
})
const cli = createCli({ name: 'peer', version: '1', family, commands: [doctor, save], contexts: {},
  doctor: invocation(doctor, {}), output: { artifacts: { directory: 'artifacts', forbiddenRoots: [] } } })
const directory = mkdtempSync(fileURLToPath(new URL('../_build/peer-', import.meta.url)))
try {
  const file = directory + '/payload.json'
  writeFileSync(file, '{ "setting": 42 }\n')
  const inputs = [['version'], ['status'], ['check', '--file', file], ['save', '--file', file],
    ['check', "--text=α '🌍'"], ['save', '--text=a\nb'], ['save', '--file', file, '--text=α'],
    ['check', '--file', file, '--text=α'], ['check'], ['save'], ['not-found']]
  for (const args of inputs) {
    for (const json of [true, false]) {
      const argv = json ? [...args, '--json'] : args
      const ts = await runCli(cli, { argv, signal: new AbortController().signal, env: {} })
      const native = spawnSync(peer, argv, { encoding: 'utf8', cwd: directory })
      assert.equal(native.status, ts.exitCode, JSON.stringify({ argv, ts, error: native.stderr }))
      assert.equal(native.stderr, ts.stderr)
      if (json) {
        const decoded = spawnSync(peer, ['decode'], { input: ts.stdout, encoding: 'utf8' })
        assert.equal(decoded.status, 0, decoded.stderr)
        assert.deepEqual(decodeEnvelope(JSON.parse(native.stdout)), JSON.parse(ts.stdout))
      } else {
        assert.equal(native.stdout, ts.stdout)
      }
    }
  }
  console.log('Compared ' + inputs.length + ' invocations in text and JSON, including both envelope decoders.')
} finally {
  rmSync(directory, { recursive: true, force: true })
}
