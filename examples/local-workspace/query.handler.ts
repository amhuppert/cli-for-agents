import { bytes, fitPage, invocation, runner, type Elision, type HandlerInput, type JsonData, type Page, type ReadHandler, type FamilyCode } from 'cli-for-agents';
import { hint } from 'cli-for-agents/guidance';
import type { Workspace } from './app.js';
import { query, show, type querySpec, type errors } from './commands.js';
type Row = { id: string; title: string };
const renderPage = (data: JsonData<Page<Row | Elision>>): string => `items: ${JSON.stringify(data.items)}\nomission: ${JSON.stringify(data.omission)}`;
const handler: ReadHandler<typeof querySpec, Workspace, typeof errors.definitions> = { run: runner<HandlerInput<typeof querySpec, Workspace, typeof errors.definitions>, Page<Row | Elision>, FamilyCode<typeof errors.definitions>>({
  run: async ({ ctx, app }) => {
    const { limit, cursor, tag, text } = ctx.flags;
    const selected = app.state.nodes.filter(node => tag.every(value => node.tags.includes(value))
      && [text ?? '', ...ctx.args.terms].every(term => node.title.toLowerCase().includes(term.toLowerCase())));
    const items = selected.slice(cursor, cursor + limit).map(({ id, title }) => ({ id, title }));
    // Rows are cut by their rendered bytes as well as by --limit, so the continuation always fits.
    const data = fitPage<Row>({ items, total: { kind: 'unknown' }, more: cursor + limit < selected.length, text: renderPage, budget: bytes(8192),
      reveal: returned => invocation(query, { args: { terms: ctx.args.terms }, flags: { limit, cursor: cursor + returned, tag, ...(text === undefined ? {} : { text }) } }),
      detail: row => invocation(show, { args: { id: row.id } }) });
    return { ok: true, data, hint: hint(invocation(query, { flags: { text: text ?? '' } }), 'Search workspace titles') };
  },
  text: renderPage,
}) };

export default handler;
