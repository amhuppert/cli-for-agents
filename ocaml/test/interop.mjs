// One registry in each language. Run from identical filesystem state so absolute
// manifest paths, content hashes, and byte limits are comparable without masking.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, readlinkSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { bytes, commandsFor, count, defineErrors, elide, invocation, mutation, page, recoveryFacts } from 'cli-for-agents'
import { commandReference, createCli, decodeEnvelope, main, nodeHost, runCli } from 'cli-for-agents/runtime'
import { runForTest } from 'cli-for-agents/testing'
import * as help from './help-interop.mjs'
import * as input from './input-interop.mjs'
import * as output from './output-interop.mjs'

const peer = fileURLToPath(new URL('../_build/default/test/peer.exe', import.meta.url))
const errors = defineErrors({ PROBLEM: { exitClass: 'failed', description: 'Review the input.' } })
const family = commandsFor()({ errors, globalFlags: {} })
const base = { requires: 'none', args: [], flags: {}, description: 'Example.' }
const doctor = family.defineCommand({ ...base, path: 'status', summary: 'Inspect.', effects: 'read' }, {
  examples: [{ why: 'Inspect.' }],
  handler: async () => ({ default: { run: async () => ({ ok: true, data: { ready: true } }) } })
})
const save = family.defineCommand({ ...base, path: 'save', summary: 'Save.', effects: 'write',
  payload: { maxBytes: bytes(1024), validatePath: 'check', examples: [{ payload: {}, why: 'Empty.' }],
    combinedWhy: 'Check both sources.', textInput: { flag: 'text', field: 'body', description: 'Text.' } } }, {
  examples: [{ file: 'data', why: 'Save.' }],
  handler: async () => ({ default: mutation({
    decode: { '~standard': { version: 1, vendor: 'peer', validate: value => value.invalid === true
      ? { issues: [{ message: 'Invalid data.' }] } : { value } } },
    prepare: async ({ payload }) => ({ ok: true, preview: payload, text: 'Ready.', value: null }),
    commit: async ({ prepared }) => ({
      effect: 'applied', recovery: recoveryFacts([{ kind: 'item', id: '1' }]),
      result: { ok: true, outcome: { state: 'saved', id: '1' }, data: prepared.payloadHash }
    })
  }) })
})
const listing = family.defineCommand({ ...base, path: 'listing', summary: 'Inspect.', effects: 'read' }, {
  examples: [{ why: 'Inspect.' }],
  handler: async () => ({ default: { run: async () => {
    const reveal = invocation(doctor, {})
    const item = elide('🌍', { maxBytes: bytes(4), reveal })
    return { ok: true, data: page({ items: [item], total: { kind: 'known', count: count(2) }, more: true, reveal }) }
  } } })
})
const docs = help.declarations(family)
const cli = createCli({ ...docs.options, name: 'peer', version: '1', family,
  commands: [doctor, save, listing, ...output.commands(family, errors), ...input.commands(family), ...docs.commands], contexts: output.contexts,
  guidance: output.guidance, doctor: invocation(doctor, {}),
  output: { artifacts: { directory: process.env.PEER_DIRECTORY ?? 'artifacts', forbiddenRoots: [] } } })
function onSpill(s) {
  writeFileSync('spill', [s.commandPath, s.level ?? '-', s.format, s.inlineBytes, s.maxBytes].join(' '))
}
if (process.argv[2] === '--peer') await main(cli, { argv: process.argv.slice(3), onSpill })

const directory = mkdtempSync(fileURLToPath(new URL('../_build/peer-', import.meta.url)))
const original = process.cwd()
function reset() {
  rmSync('spill', { force: true })
  rmSync('artifacts', { recursive: true, force: true })
  mkdirSync('artifacts')
  writeFileSync('artifacts/taken', 'old')
  symlinkSync('taken', 'artifacts/link')
  symlinkSync('../payload.json', 'artifacts/escape')
}
function files() {
  return Object.fromEntries(readdirSync('.', { recursive: true, withFileTypes: true })
    .filter(entry => entry.isFile() || entry.isSymbolicLink()).map(entry => {
      const path = (entry.parentPath ?? entry.path) + '/' + entry.name
      return [path, entry.isSymbolicLink() ? readlinkSync(path) : [statSync(path).mode & 0o777, readFileSync(path)]]
    }))
}

const cases = [
  ['docs', '--help'], ['docs', 'show', '--help'], ['docs', 'unlock', '--help'],
  ['listing'], ['docs', 'show'], ['docs', 'unlock'], ['docs', 'missing'], ['docs', 'show', 'bad'],
  ['status', '--' + 'x'.repeat(650)], ['status', '--out='], ['save', '--file='],
  ['status', '--help=bad'], ['status', '--help', '--version'],
  ['version'], ['exit-codes'], ['--help'], ['status'], ['status', '--help'], ['check', '--help'],
  ['save', '--help'], ['large', '--help'], ['binary', '--help'], ['planned', '--help'],
  ['check', '--file=payload.json'], ['save', '--file=payload.json'], ['check', "--text=α '🌍'"],
  ['save', '--text=a\nb'], ['save', '--file=payload.json', '--text=α'],
  ['check', '--file=payload.json', '--text=α'], ['check'], ['save'], ['save', '--file=bad.json'],
  ['check', '--file=bad.json', '--text=x'], ['save', '--text=x', '--out=write'],
  ['check', '--text=x', '--out=check'], ['status', '--help', '--out=file'],
  ['status', '--version', '--out=file'], ['not-found'], ['"\n\\\u007f🌍'.repeat(12)],
  ['save', '--text-' + 'x'.repeat(130)], ['status', '--jsom'], ['save', '--text-fiel'], ['--unknown'], ['status', '--help=false'],
  ['inputs', '--mode=x', '--n=7'], ['inputs', '--n=7', '--mode=x'], ['inputs', '--body=漢漢漢漢漢漢'],
  ['save', '--text=' + '🌍'.repeat(260)], ['inputs', 'extra', '--mode=x'],
  ['inputs', '--mode=c'], ['inputs', '--n=6'], ['inputs', '--body=a', '--body-file=literal.txt'],
  ['inputs', '--mode=a', '--mode=b'], ['inputs', '--n'], ['inputs', '--fast=3'],
  ...['large', 'tail', 'planned', 'fail', 'wide', 'tiny', 'detail', 'paired', 'ordered', 'binary', 'guided', 'oversized'].map(path => [path]),
  ['large', '--more'], ['large', '--full'], ['large', '--more', '--out=more'],
  ['large', '--full', '--out=full'], ['fail', '--out=fail'], ['ordered', '--out=out'],
  ['binary', '--out=taken'], ['planned', '--out=export'],
  ...['taken', 'link', 'escape', 'taken/child', 'missing/child', '../escape', '.', 'a'.repeat(64) + '-file',
    'A'.repeat(64) + '-file', '🌍'.repeat(180)].map(path => ['status', '--out=' + path]),
  ['labels'], ...['pages', 'audit'].flatMap(path => [[path], ...[4, 5, 6, 11, 38, 40].map(from => [path, '--from=' + from])]),
  ['stamp', '--help'], ['stamp-check', '--help'], ['stamp-check', '--file=payload.json'],
  ['stamp-check', '--file=payload.json', '--out=check'], ['stamp', '--file=payload.json', '--out=copy'], ['stamp', '--file=payload.json'],
  ['pressure'], ['pressure', '--out=missing/x.json'], ['crowded'], ['crowded', '--full'],
  ...input.cases
]

function processRun(executable, argv, stdin, env = {}) {
  const result = spawnSync(executable, argv, { input: stdin, encoding: 'utf8', env })
  if (result.error) throw result.error
  assert.equal(result.signal, null)
  return { ...result, exitCode: result.status }
}

async function cancelledRun(argv, env) {
  const control = new AbortController()
  const after = (stage, value) => {
    if (env.PEER_CANCEL === stage) control.abort()
    return value
  }
  const host = await nodeHost()
  const files = {
    ...host.files,
    read: async (...args) => after('read', await host.files.read(...args)),
    canonicalPath: async path => after(path === 'artifacts' ? 'policy' : 'destination', await host.files.canonicalPath(path)),
    writeAtomic: async (...args) => after('publish', await host.files.writeAtomic(...args))
  }
  after('start')
  const result = await runCli(cli, { argv, env, host: { ...host, files }, signal: control.signal })
  assert.ok(control.signal.aborted, env.PEER_CANCEL)
  assert.equal(result.exitCode, env.PEER_CANCEL === 'publish' ? 0 : 1)
  return result
}

async function compare(argv, json, stdin, env = {}) {
  reset()
  const ts = env.PEER_CANCEL ? await cancelledRun(argv, env) : stdin === undefined
    ? await runCli(cli, { argv, signal: new AbortController().signal, env, onSpill })
    : processRun(process.execPath, [fileURLToPath(import.meta.url), '--peer', ...argv], stdin, env)
  const expected = files()
  reset()
  const native = processRun(peer, argv, stdin, env)
  assert.equal(native.status, ts.exitCode, native.stderr.slice(0, 400) || native.stdout.slice(0, 400))
  assert.equal(native.stderr, ts.stderr)
  assert.equal(native.stdout, ts.stdout)
  assert.deepEqual(files(), expected)
  if (json) {
    const decoded = processRun(peer, ['decode'], ts.stdout)
    assert.equal(decoded.status, 0, decoded.stderr)
    assert.deepEqual(decodeEnvelope(JSON.parse(native.stdout)), JSON.parse(ts.stdout))
  }
}

try {
  process.chdir(directory)
  input.fixtures(directory)
  writeFileSync('payload.json', '{ "setting": 42 }\n')
  writeFileSync('bad.json', '{"invalid":true}')
  const failures = []
  for (const args of cases) {
    for (const json of [true, false]) {
      const argv = json ? [...args, '--json'] : args
      try { await compare(argv, json) }
      catch (error) {
        failures.push(argv)
        console.error(JSON.stringify(argv), error.message.slice(0, 1500))
      }
    }
  }
  // Exercise the process adapter and inject cancellation at matching host boundaries.
  const processes = [
    [['inputs', '--body-file=-'], '\ufeff\0🌍'],
    [['check', '--file=-'], '{"x":1}'],
    [['large'], ''],
    ...[['large'], ['status', '--help'], ['status', '--out=file'], ['binary']].map(args =>
      [args, '', { PEER_DIRECTORY: 'payload.json' }]),
    ...['start', 'read'].map(stage => [['save', '--file=payload.json'], undefined, { PEER_CANCEL: stage }]),
    ...['policy', 'destination', 'publish'].map(stage => [['binary', '--out=taken'], undefined, { PEER_CANCEL: stage }])
  ]
  for (const json of [true, false]) {
    for (const [args, stdin, env] of processes) await compare(json ? [...args, '--json'] : args, json, stdin, env)
  }
  // An effective JSON format supplied by the testkit also permits a bounded export.
  reset()
  const override = await runForTest(cli, ['status', '--out=taken'], { format: 'json', host: await nodeHost() })
  const expected = files()
  reset()
  const exported = processRun(peer, ['status', '--out=taken', '--json'])
  assert.equal(exported.exitCode, 0)
  assert.equal(exported.stdout, override.stdout)
  assert.deepEqual(files(), expected)

  // Agreement alone would pass if both checks inherited their write's binary export.
  reset()
  const before = files()
  const check = processRun(peer, ['stamp-check', '--file=payload.json', '--out=check'])
  assert.equal(check.exitCode, 2, 'a check refuses a text destination')
  assert.match(check.stderr, /--out on "stamp-check" saves JSON data/)
  assert.deepEqual(files(), before)

  const reference = processRun(peer, ['reference'])
  assert.equal(reference.status, 0, reference.stderr)
  assert.equal(reference.stdout, commandReference(cli))
  assert.equal(failures.length, 0, failures.length + ' parity failures')
  console.log('Compared ' + (cases.length + processes.length) + ' invocations in text and JSON, including files and both decoders.')
} finally {
  process.chdir(original)
  rmSync(directory, { recursive: true, force: true })
}
