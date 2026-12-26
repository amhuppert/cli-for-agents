import { bytes, defineFlow, defineGroup } from 'cli-for-agents'

export function declarations(family) {
  const base = { effects: 'read', requires: 'none' }
  const handler = async () => { throw Error('Help loaded a handler.') }
  const show = family.defineCommand({
    ...base, path: 'docs show', summary: 'Show.', description: 'Read a document.', dynamicHelp: true,
    args: [{ name: 'view', description: 'View.', value: { kind: 'enum', values: ['draft', 'final'] } }],
    flags: {
      tag: { description: 'Tag.', value: { kind: 'string', maxLength: 64, minLength: 1 }, repeatable: true },
      size: { description: 'Size.', value: { kind: 'integer', min: 1, max: 5 }, default: 2 },
      token: { description: 'Access.', value: { kind: 'string' }, secret: true, credential: { env: 'TOKEN' } }
    },
    skills: [{ readWhen: 'Before reading.', path: 'guide.md' }],
    sections: [{ title: 'Scope', kind: 'paragraphs', paragraphs: ['One document.'] },
      { kind: 'list', title: 'Views', items: ['Draft', 'Final'] }],
    related: [{ path: 'status', description: 'Check readiness.' }]
  }, { examples: [{ args: { view: 'draft' }, flags: { tag: ['first', 'two words'] }, why: 'Inspect a draft.' }], handler })
  const unlock = family.defineCommand({
    ...base, path: 'docs unlock', summary: 'Unlock.', description: 'Access a document.',
    args: [{ name: 'id', description: 'Document.', value: { kind: 'string' } }],
    flags: {
      preview: { description: 'Preview.', value: { kind: 'boolean' } },
      password: { description: 'Password.', value: { kind: 'string' }, required: true, secret: true }
    }
  }, { examples: [{ flags: { preview: true, password: 'hidden' }, args: { id: 'paper' }, why: 'Unlock.' }], handler })
  return {
    commands: [show, unlock],
    options: {
      documentation: { directory: 'docs' },
      groups: [defineGroup({ path: 'docs', summary: 'Documents.', description: 'Inspect documents.' })],
      flows: [defineFlow({ id: 'browse', steps: [
        { command: unlock, description: 'Unlock first.' }, { command: show, description: 'Read one document.' }
      ] })],
      helpContext: { maxBytes: bytes(256), load: async () => [
        async ({ path }) => [{ text: 'Context for ' + path }, { text: 'Ready.' }]
      ] }
    }
  }
}
