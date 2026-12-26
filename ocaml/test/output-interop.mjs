// Output and guidance declarations paired with peer.ml.
import { binaryArtifact, bytes, fitPage, invocation, mutation, recoveryFacts, runner } from 'cli-for-agents'
import { defineReminderRule, defineSteering, evaluateGuidance, hint, instruction } from 'cli-for-agents/guidance'

export const contexts = {
  fallible: async () => ({ ok: true, app: {}, release: () => { throw Error('Release failed.') } })
}

export const guidance = {
  conflictSink: () => {},
  load: async () => ({ default: ({ command, guided }) => {
    const { path } = command.spec
    const reminder = (id, text, when = () => true) => defineReminderRule({
      id, appliesTo: [command], when, priority: 1, text: () => text
    })
    const rules = []
    if (path === 'guided' || path === 'oversized') {
      rules.push(reminder('review', path === 'guided' ? 'Review.' : 'x'.repeat(1100), () => guided))
    }
    if (path === 'paired') rules.push(reminder('review', 'Review.'))
    if (path === 'pressure') {
      rules.push(reminder('a', 'a'.repeat(600)), reminder('b', 'b'.repeat(600)),
        defineSteering({ id: 'wait', appliesTo: [command], when: () => true,
          tier: 'instruction', render: () => instruction('rule', 'Wait.') }))
    }
    return evaluateGuidance({ command, state: null, rules, eventSink: () => {
      if (path === 'paired') throw Error('Sink failed.')
    } })
  } })
}

// Row 5 cannot fit any page, and other rows vary in length and encoded size.
const rows = Array.from({ length: 40 }, (_, id) => ({ id, text: '🌍'.repeat(id === 5 ? 2500 : id * 37 % 90) }))
const audit = page => ({ findings: page, returned: page.omission.returned })
const auditText = ({ findings }) => [...findings.items.map(row => row.elided
  ? `hint: row ${row.sourceIndex} withheld (${row.bytes} bytes)` : `${row.id} ${row.text}`),
  '', `Omission: ${JSON.stringify(findings.omission)}`].join('\n')
function pages(family, path, wrapped) {
  const run = async ({ ctx }) => {
    const { from } = ctx.flags
    const at = id => invocation(ctx.command, { flags: { from: id } })
    const page = fitPage({ items: rows.slice(from, from + 30), total: { kind: 'unknown' }, more: from + 30 < rows.length,
      reveal: returned => at(from + returned), detail: row => at(row.id), budget: bytes(8192),
      ...(wrapped ? { respond: value => ({ data: audit(value), text: auditText(audit(value)) }) } : {}) })
    return { ok: true, data: wrapped ? audit(page) : page }
  }
  return family.defineCommand({
    path, requires: 'none', args: [], description: 'Example.', summary: 'Inspect.', effects: 'read', maxBytes: bytes(8192),
    flags: { from: { description: 'First row.', value: { kind: 'integer', min: 0, max: 100 }, default: 0 } }
  }, { examples: [{ why: 'Inspect.' }], handler: async () => ({ default: { run: wrapped ? runner({ run, text: auditText }) : run } }) })
}

// The check of a write that exports bytes is still an ordinary read.
function stamp(family) {
  return family.defineCommand({
    path: 'stamp', requires: 'none', args: [], flags: {}, description: 'Example.', summary: 'Save.', effects: 'write', output: 'binary',
    payload: { maxBytes: bytes(1024), validatePath: 'stamp-check', examples: [{ payload: {}, why: 'Empty.' }] }
  }, {
    examples: [{ file: 'data', why: 'Save.' }, { file: 'data', out: 'copy', why: 'Name the export.' }],
    handler: async () => ({ default: mutation({
      decode: { '~standard': { version: 1, vendor: 'peer', validate: value => ({ value }) } },
      prepare: async () => ({ ok: true, text: 'Ready.', value: null }),
      commit: async () => ({ effect: 'applied', recovery: recoveryFacts([{ kind: 'item', id: '1' }]),
        result: { ok: true, binary: binaryArtifact({ basename: 'stamp.bin', mediaType: 'application/octet-stream',
          summary: 1, bytes: new Uint8Array([1]) }) } })
    }) })
  })
}

export function commands(family, errors) {
  const read = (path, run, spec = {}) => family.defineCommand({
    path, requires: 'none', args: [], flags: {}, description: 'Example.', summary: 'Inspect.', effects: 'read', ...spec
  }, {
    examples: [{ why: 'Inspect.' }],
    handler: async () => ({ default: { run, ...(spec.levels
      ? { levels: Object.fromEntries(Object.keys(spec.levels).map(name => [name, run])) } : {}) } })
  })
  const single = '🌍'.repeat(2600)
  const large = runner({ run: async () => ({ ok: true, data: 'first\n' + single + '\nlast' }), text: value => value })
  const fail = (text = 'one\n\nthree\nfour\nfive') => runner({
    run: async () => ({ ok: false, data: null, error: errors.error('PROBLEM', {
      message: 'Failed.', issues: [{ code: 'bad', message: 'Review.' }], details: { x: 1 } }) }),
    text: () => text
  })
  const guided = async () => ({ ok: true, instruction: instruction('ops', 'Stop.'), data: null })
  const pressure = runner({
    run: async () => ({ ok: false, data: null, instruction: instruction('ops', 'Stop.'),
      error: errors.error('PROBLEM', { message: 'Failed.',
        issues: Array.from({ length: 4 }, () => ({ code: 'bad', message: 'Review.' })) }) }),
    text: () => { throw Error('Render failed.') }
  })
  const crowded = async ({ ctx }) => ({
    ok: true, data: null, hint: hint(invocation(ctx.command, {}), 'Show ' + 'h'.repeat(440)),
    issues: Array.from({ length: 20 }, () => ({ code: 'warning', message: 'i'.repeat(400) }))
  })
  const full = { output: 'artifact-eligible' }
  return [
    read('large', large, { maxBytes: bytes(8192), levels: { more: { output: 'bounded' }, full } }),
    read('tail', large, { maxBytes: bytes(8192), presentation: 'outcome' }),
    read('planned', runner({ run: async () => ({ ok: true, data: single }), text: value => value }),
      { maxBytes: bytes(8192), output: 'artifact-eligible' }),
    read('fail', fail()),
    read('wide', fail(single)),
    read('detail', fail(), { failureDetail: bytes(1024) }),
    read('tiny', fail(), { failureDetail: bytes(3) }),
    read('paired', async () => ({ ok: false, error: errors.error('PROBLEM', {
      message: 'Failed.', details: { z: 9, marker: '\x7f' }, issues: [{ code: 'bad', path: ['a'], message: 'Review.' }] }) })),
    read('ordered', async () => ({ ok: true, data: { z: 1e-7, a: [-0, '🌍', 1e20, '\ud800', '\\udfff', { '\udfff': true }] } })),
    read('binary', async () => ({ ok: true, binary: binaryArtifact({ basename: 'export.bin',
      mediaType: 'application/octet-stream', summary: 3, bytes: new Uint8Array([0, 255, 120]) }) }), { output: 'binary' }),
    read('guided', guided),
    read('oversized', guided),
    read('pressure', pressure, { requires: 'fallible', output: 'artifact-eligible' }),
    read('crowded', crowded, { maxBytes: bytes(8192), levels: { full } }),
    read('labels', runner({ run: async () => ({ ok: true, data: null }),
      text: () => 'a\n\n \u00a0Hint: b\n\noutcome: c\nhinted: d\u00a0\n \u3000' })),
    pages(family, 'pages', false),
    pages(family, 'audit', true),
    stamp(family)
  ]
}
