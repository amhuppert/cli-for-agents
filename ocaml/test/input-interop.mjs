import { symlinkSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { bytes, matching } from 'cli-for-agents'

export function commands(family) {
  const flags = {
    url: { description: 'Address.', value: { kind: 'url' } },
    code: { description: 'Find a code.', value: { kind: 'pattern', pattern: '[A-Z]{2}\\d+', description: 'a code' } },
    tag: { description: 'Tag.', value: { kind: 'pattern', pattern: '^.$', description: 'one scalar' } },
    custom: { description: 'Custom.', value: matching('(a|b)', 'a or b', x => x === 'a' || x === 'b') },
    body: { description: 'Prose.', value: { kind: 'string', maxLength: 6 }, fileSource: { maxBytes: bytes(16) } },
    n: { description: 'Count.', value: { kind: 'integer', min: 0, max: 5 } },
    fast: { description: 'Speed.', value: { kind: 'boolean' } },
    item: { description: 'Item.', value: { kind: 'id', domain: 'item' } },
    mode: { description: 'Mode.', value: { kind: 'enum', values: ['a', 'b'] } },
    source: { description: 'File.', value: { kind: 'file', maxBytes: bytes(32) } },
  }
  return [family.defineCommand({
    path: 'inputs', summary: 'Inspect inputs.', description: 'Example.', requires: 'none',
    effects: 'read', args: [], flags
  }, {
    examples: [{ why: 'Inspect.' }],
    handler: async () => ({ default: { run: async ({ ctx: { flags, inputFiles } }) =>
      ({ ok: true, data: { body: flags.body ?? '', inputFiles } }) } })
  })]
}

export function fixtures(directory) {
  const files = {
    'literal.txt': '\uFEFF\x00🌍', 'empty.txt': '', 'seven.txt': '🌍🌍🌍!', 'big.txt': 'x'.repeat(17),
    'invalid.txt': Buffer.from([255]), 'dup.json': '{"nested":[{"x":0,"\\u0078":1}]}',
    'nested-dup.json': '['.repeat(240) + '{"a":1,"a":0}' + ']'.repeat(240),
    'high.json': '{"x":"\\ud800"}', 'low.json': '{"x":"\\uDFFF"}', 'key.json': '{"\\ud800":1}',
    'pair.json': '{"emoji":"\\ud83c\\udf0d","literal":"\\\\ud800"}',
    'unquoted.json': '{"a":1, b:2}', 'missing-comma.json': '[1 foo]',
    'unterminated.json': '[1,', 'bare.json': 'NO-RAW-CONTENT', 'trailing.json': '{"a":0,}',
    'multiline.json': '{\n  "🌍":true "x":42}', 'colon.json': '{"a" "x"}', 'number.json': '[1e400]',
    'array-gap.json': '[42 42]', 'nested.json': '{"a":{"b":"}\\"a\\":"},"c":[{"b":1},{"b":2}]}',
    'already.json': '{"body":null}', 'array.json': '[]',
    'merged.json': '{"f":1e-7,"numbers":[1.0,-0.0,1e21,10000000000000000000000,9007199254740993],"10":10,"2":2,"note":"\\u007f"}',
  }
  for (const [path, value] of Object.entries(files)) writeFileSync(join(directory, path), value)
  symlinkSync('loop.txt', join(directory, 'loop.txt'))
}

// Both peers exercise the same URL inventory. Assert the intended classifications
// independently in tests/registry.test.mjs.
export const urls = {
  accepted: ['http://example.test', 'HTTPS://user:pass@example.test:65535/a?q#f',
    'file:///tmp/x', 'mailto:a@example.test', 'custom+v1:a', 'ws://[::1]:80', 'https://β.test'],
  refused: ['../x', '1:a', 'http:x', 'https:///foo', 'ws://:123', 'http://x:65536', 'ftp://[bad]',
    'https://bad host', 'https://example.test/a b', 'foo:\nbar', 'ws://[::1]%zone', 'http://x\\y']
}
export const cases = [
  ...[...urls.accepted, ...urls.refused].map(url => ['inputs', '--url=' + url]),
  ...['--help', '--code=before-DF42-after', '--code=DF', '--tag=🌍', '--tag=a\n', '--tag=\u2029',
    '--custom=b', '--custom=ab', '--body=🌍', '--n=5', '--fast', '--mode=a', '--item=item-2']
    .map(flag => ['inputs', flag]),
  ...['literal.txt', 'empty.txt', 'seven.txt', 'big.txt', 'invalid.txt', 'missing "x"', '.', 'big.txt/x',
    'loop.txt', '/dev/null', 'x'.repeat(600), 'x\x7f', '\x01'.repeat(200)].map(path => ['inputs', '--body-file=' + path]),
  ['inputs', '--source=./literal.txt', '--body-file=empty.txt'],
  ...['bare.json', 'empty.txt', 'trailing.json', 'multiline.json', 'unterminated.json',
    'high.json', 'low.json', 'key.json', 'unquoted.json', 'missing-comma.json',
    'array-gap.json', 'colon.json', 'number.json', 'nested.json', 'nested-dup.json'].map(path => ['save', '--file=' + path]),
  ['save', '--file=pair.json', '--text=x'],
  ['save', '--file=dup.json'], ['save', '--text=control\x7f'], ['save', '--file=merged.json', '--text=🌍'],
  ['save', '--file=merged.json', '--text-file=literal.txt'],
  ['check', '--file=merged.json', '--text=🌍'],
  ['save', '--file=already.json', '--text-file=literal.txt'], ['check', '--file=array.json', '--text=sample'],
  ['check', '--file=merged.json', '--text=' + '🌍'.repeat(240)]
]
