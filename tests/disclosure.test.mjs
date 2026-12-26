import assert from "node:assert/strict";
import test from "node:test";
import { bytes, commandsFor, count, defineErrors, elide, invocation, page, runner } from "cli-for-agents";
import { createCli, renderInvocation } from "cli-for-agents/runtime";
import { createTestHost, runForTest } from "cli-for-agents/testing";

const family = commandsFor()({ errors: defineErrors({}), globalFlags: {} });
const spec = {
  path: "list", summary: "List records", description: "Inspect a page of records.",
  requires: "none", effects: "read", args: [],
  flags: {
    cursor: { description: "Cursor", value: { kind: "string" } },
    filter: { description: "Filter", value: { kind: "string" }, repeatable: true },
    limit: { description: "Page size", value: { kind: "integer", min: 1 } },
  },
  levels: { full: { output: "bounded" } },
};
const binding = { examples: [{ why: "Inspect records" }], handler: async () => { throw new Error("Page construction must not load a handler"); } };
const read = family.defineCommand(spec, binding);
const { levels: _levels, ...writeSpec } = spec;
const write = family.defineCommand({ ...writeSpec, path: "delete", effects: "write" }, binding);
const reveal = invocation(read, { flags: { cursor: "next ' page", filter: ["open", "owner:a b"], limit: 2 }, level: "full" });
createCli({ name: "records", version: "1", family, commands: [read, write], contexts: {}, doctor: invocation(read, {}),
  output: { artifacts: { resolve() { throw new Error("Page construction must not resolve artifact policy"); } } },
});
const unknown = { kind: "unknown" };
const known = value => ({ kind: "known", count: count(value) });

for (const [name, items, total, more] of [
  ["complete known result", [{ id: "a" }, { id: "b" }], known(2), false],
  ["truncated known result", [{ id: "a" }, { id: "b" }], known(8), true],
  ["complete unknown result", [{ id: "a" }], unknown, false],
  ["truncated unknown result", [{ id: "a" }], unknown, true],
  ["empty known result", [], known(0), false],
  ["empty unknown result", [], unknown, false],
  ["empty truncated known page", [], known(8), true],
  ["empty truncated unknown page", [], unknown, true],
  ["final partial page", [{ id: "last" }], known(8), false],
  ["empty page past the end", [], known(8), false],
]) {
  test(`public page describes ${name} with exact returned count`, () => {
    const result = page({ items, total, more, ...(more ? { reveal } : {}) });
    assert.deepEqual(result, { items, omission: { returned: count(items.length), total, truncated: more, ...(more ? { reveal } : {}) } });
    assert.equal(Object.hasOwn(result.omission.total, "count"), total.kind === "known");
    assert.equal(Object.hasOwn(result.omission, "reveal"), more);
  });
}

test("continuation retains filters, cursor and selected view as plain JSON", () => {
  const result = page({ items: [{ id: "a" }], total: known(8), more: true, reveal });
  assert.deepEqual(result.omission.reveal, reveal);
  assert.deepEqual(result.omission.reveal.flags, {
    cursor: "next ' page", filter: ["open", "owner:a b"], limit: 2, full: true,
  });
  assert.equal(renderInvocation(result.omission.reveal, "records"), renderInvocation(reveal, "records"));
});

test("page snapshots only supplied JSON data so later mutation cannot invalidate counts", () => {
  const source = { items: [{ id: "a", tags: ["open"] }], total: known(8), more: true, reveal };
  const result = page(source);
  source.items.push({ id: "b" });
  source.items[0].tags.push("changed");
  source.total.count = 0;
  source.reveal = invocation(write, {});
  assert.deepEqual(result.items, [{ id: "a", tags: ["open"] }]);
  assert.deepEqual(result.omission, { returned: 1, total: known(8), truncated: true, reveal });
  assert.throws(() => result.items.push({ id: "c" }), TypeError);
  assert.throws(() => { result.items[0].id = "changed"; }, TypeError);
  assert.throws(() => { result.omission.returned = 9; }, TypeError);
  assert.throws(() => { result.omission.total.count = 0; }, TypeError);
});

// Intentionally malformed JavaScript values exercise the public erased boundary.
for (const [name, source, pattern] of [
  ["total below returned", { items: [1, 2], total: known(1), more: false }, /total|count/i],
  ["more with exhausted total", { items: [1], total: known(1), more: true, reveal }, /total|count/i],
  ["more with zero total", { items: [], total: known(0), more: true, reveal }, /total|count/i],
  ["caller-supplied returned count", { items: [1], total: known(1), more: false, returned: 9 }, /fields|count/i],
  ["missing continuation", { items: [], total: unknown, more: true }, /reveal|continuation|fields/i],
  ["mutating continuation", { items: [], total: unknown, more: true, reveal: invocation(write, {}) }, /read|effect/i],
  ["malformed continuation", { items: [], total: unknown, more: true, reveal: { ...reveal, args: "x" } }, /invocation|tokens/i],
  ["continuation on complete page", { items: [], total: unknown, more: false, reveal }, /reveal|continuation|fields/i],
  ["unknown total with count", { items: [], total: { kind: "unknown", count: 0 }, more: false }, /fields|total/i],
  ["known total without count", { items: [], total: { kind: "known" }, more: false }, /fields|total|integer/i],
  ["negative total", { items: [], total: { kind: "known", count: -1 }, more: false }, /integer|count/i],
  ["fractional total", { items: [], total: { kind: "known", count: 1.5 }, more: false }, /integer|count/i],
  ["unsafe total", { items: [], total: { kind: "known", count: Number.MAX_SAFE_INTEGER + 1 }, more: false }, /integer|count/i],
  ["invalid total kind", { items: [], total: { kind: "estimated", count: 8 }, more: false }, /total/i],
  ["nonboolean more", { items: [], total: unknown, more: "false" }, /more|boolean/i],
  ["nonarray items", { items: { length: 1 }, total: unknown, more: false }, /array|items/i],
  ["sparse items", { items: Array(2), total: unknown, more: false }, /dense|JSON/i],
  ["nonfinite item", { items: [NaN], total: unknown, more: false }, /JSON/i],
]) {
  test(`page rejects ${name}`, () => assert.throws(() => page(source), pattern));
}

test("elide keeps a value that fits and withholds a larger one behind its measured size and read", () => {
  const record = { id: "r1", notes: ["short"] };
  const kept = elide(record, { maxBytes: bytes(64), reveal });
  assert.deepEqual(kept, record);
  assert.notEqual(kept, record);
  assert.ok(Object.isFrozen(kept) && Object.isFrozen(kept.notes));
  const text = "é".repeat(40);
  assert.deepEqual(elide(text, { maxBytes: bytes(82), reveal }), text);
  const withheld = elide(text, { maxBytes: bytes(81), reveal });
  assert.deepEqual(withheld, { elided: true, bytes: 82, reveal });
  assert.ok(Object.isFrozen(withheld));
  assert.match(renderInvocation(withheld.reveal, "records"), /--cursor/);
});

test("elide refuses a write reveal, an invalid limit and non-JSON values", () => {
  const writeReveal = invocation(write, {});
  assert.throws(() => elide("x".repeat(10), { maxBytes: bytes(2), reveal: writeReveal }), TypeError);
  assert.throws(() => elide("x", { maxBytes: -1, reveal }), TypeError);
  assert.throws(() => elide({ value: undefined }, { maxBytes: bytes(64), reveal }), TypeError);
  assert.throws(() => elide("x", { maxBytes: bytes(64), reveal, extra: true }), TypeError);
});

// LIB-6: a page sized by its rendered UTF-8 bytes keeps its continuation inline.
import { fitPage, protocolLimits } from "cli-for-agents";
const { levels: _showLevels, ...showSpec } = spec;
const show = family.defineCommand({ ...showSpec, path: "show", flags: {}, args: [{ name: "id", description: "ID", value: { kind: "string" } }] }, { ...binding, examples: [{ args: { id: "r1" }, why: "Inspect one record" }] });
createCli({ name: "records-show", version: "1", family, commands: [read, show], contexts: {}, doctor: invocation(read, {}), output: { artifacts: { directory: "/a", forbiddenRoots: [] } } });
const next = returned => invocation(read, { flags: { cursor: String(returned) } });
const detail = row => invocation(show, { args: { id: row.id } });
const longRows = (count, characters = 600) => Array.from({ length: count }, (_, index) => ({ id: `r${index}`, title: "😀".repeat(characters) }));
const pageBytes = (value, text = data => JSON.stringify(data, null, 2)) => Math.max(Buffer.byteLength(JSON.stringify(value)), Buffer.byteLength(text(value)));
test("fitPage keeps the rows that fit by UTF-8 bytes and continues after the last kept row", () => {
  const rows = longRows(20);
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget: bytes(8192) });
  assert.ok(result.items.length >= 1 && result.items.length < 20, `kept ${result.items.length}`);
  assert.deepEqual(result.items, rows.slice(0, result.items.length));
  assert.equal(result.omission.truncated, true);
  assert.deepEqual(result.omission.reveal, next(result.items.length));
  assert.ok(pageBytes(result) <= 8192 - protocolLimits.pageReserve, "the page leaves its reserve for the envelope and guidance");
  const oneMore = page({ items: rows.slice(0, result.items.length + 1), total: unknown, more: true, reveal: next(result.items.length + 1) });
  assert.ok(pageBytes(oneMore) > 8192 - protocolLimits.pageReserve, "the page is the longest prefix that fits");
  const longer = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget: bytes(8192 * 4) });
  assert.ok(longer.items.length > result.items.length, "a larger budget holds more rows");
});
test("fitPage measures the command's own text rendering when it is larger than the JSON", () => {
  const rows = longRows(20, 50);
  const plain = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget: bytes(8192) });
  const wide = data => data.items.map(row => `${row.id} ${"=".repeat(400)} ${row.title}`).join("\n");
  const padded = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget: bytes(8192), text: wide });
  assert.ok(padded.items.length < plain.items.length);
  assert.ok(Buffer.byteLength(wide(padded)) <= 8192 - protocolLimits.pageReserve);
});
test("a row that cannot fit alone becomes an elision carrying its detail read", () => {
  const rows = [{ id: "small", title: "a" }, { id: "huge", title: "😀".repeat(5000) }, { id: "after", title: "b" }];
  const result = fitPage({ items: rows, total: { kind: "known", count: count(3) }, more: false, reveal: next, detail, budget: bytes(8192) });
  assert.deepEqual(result.items[0], rows[0]);
  assert.deepEqual(result.items[1], { elided: true, sourceIndex: 1, bytes: Buffer.byteLength(JSON.stringify(rows[1])), reveal: detail(rows[1]) });
  assert.deepEqual(result.items[2], rows[2]);
  assert.equal(result.omission.truncated, false);
});
test("a complete page that fits carries no continuation, and an empty page stays empty", () => {
  let called = 0;
  const counted = returned => { called++; return next(returned); };
  const small = fitPage({ items: [{ id: "a", title: "x" }], total: unknown, more: false, reveal: counted, detail });
  assert.deepEqual(small.omission, { truncated: false, returned: 1, total: unknown });
  assert.equal(called, 0, "reveal is built only for a cut with rows remaining");
  const empty = fitPage({ items: [], total: { kind: "known", count: count(0) }, more: false, reveal: counted, detail });
  assert.deepEqual(empty.items, []);
  assert.equal(empty.omission.truncated, false);
  const more = fitPage({ items: [{ id: "a", title: "x" }], total: unknown, more: true, reveal: next, detail });
  assert.deepEqual(more.omission.reveal, next(1));
});
test("fitPage refuses a budget under the floor and a write continuation", () => {
  assert.throws(() => fitPage({ items: [], total: unknown, more: false, reveal: next, detail, budget: bytes(4096) }), /8192|budget/);
  assert.throws(() => fitPage({ items: longRows(20), total: unknown, more: false, reveal: () => invocation(write, {}), detail, budget: bytes(8192) }), TypeError);
});
// Checkpoint B review: fitPage edge cases.
test("fitPage builds only real continuations and never a non-advancing empty page", () => {
  const rows = [{ id: "a", title: "x".repeat(3000) }, { id: "b", title: "y".repeat(3000) }];
  const strict = returned => { if (returned >= rows.length) throw new Error("No row follows the last."); return next(returned); };
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: strict, detail, budget: bytes(8192) });
  assert.deepEqual(result.items, rows.slice(0, 1));
  assert.deepEqual(result.omission.reveal, next(1));
  let called = 0;
  const empty = fitPage({ items: [], total: unknown, more: true, reveal: returned => { called++; return next(returned); }, detail });
  assert.deepEqual(empty, { items: [], omission: { truncated: false, returned: 0, total: unknown } });
  assert.equal(called, 0);
});
test("fitPage keeps a whole terminal page that fits once an oversize row is elided", () => {
  const rows = [...Array.from({ length: 4 }, (_, index) => ({ id: `r${index}`, title: "a".repeat(850) })), { id: "huge", title: "😀".repeat(20000) }];
  const wide = returned => invocation(read, { flags: { cursor: `${returned}${"c".repeat(700)}` } });
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: wide, detail, budget: bytes(8192) });
  assert.equal(result.items.length, 5);
  assert.equal(result.omission.truncated, false);
  assert.equal(result.items[4].elided, true);
});
test("fitPage measures text after reserved labels are neutralized", () => {
  const rows = Array.from({ length: 6 }, (_, index) => ({ id: `r${index}` }));
  // Each row prints 900 raw bytes but 1,100 once every "why:" line is prefixed "| ": four rows fit raw, three neutralized.
  const render = data => data.items.map(row => Array.from({ length: 100 }, () => `why: ${row.id}`).join("\n")).join("\n");
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget: bytes(8192), text: render });
  const delivered = render(result).replace(/^why:/gm, "| why:");
  assert.ok(Buffer.byteLength(delivered) <= 8192 - protocolLimits.pageReserve, `${Buffer.byteLength(delivered)} bytes`);
});
test("fitPage refuses a detail read too large to stand in for its row", () => {
  const rows = [{ id: "huge", title: "😀".repeat(20000) }];
  const long = row => invocation(show, { args: { id: `${row.id}${"k".repeat(2000)}` } });
  assert.throws(() => fitPage({ items: rows, total: unknown, more: false, reveal: next, detail: long, budget: bytes(8192) }), /detail read/);
});
test("a first row whose page cannot fit with its continuation is elided", () => {
  const rows = [{ id: "r0", title: "z".repeat(3000) }, { id: "r1", title: "z".repeat(3000) }];
  const quoted = returned => invocation(read, { flags: { cursor: "'".repeat(900) + returned } });
  const render = data => [...data.items.map(row => row.elided ? `${row.reveal.path} (${row.bytes} bytes)` : `${row.id} ${row.title}`),
    ...(data.omission.truncated ? [`next: ${renderInvocation(data.omission.reveal, "records")}`] : [])].join("\n");
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: quoted, detail, budget: bytes(8192), text: render });
  assert.equal(result.items[0].elided, true);
  assert.ok(Buffer.byteLength(render(result)) <= 8192 - protocolLimits.pageReserve);
});
test("fitPage refuses a more marker that is not boolean", () => {
  assert.throws(() => fitPage({ items: [{ id: "a" }], total: unknown, more: "false", reveal: next, detail }), TypeError);
});
test("fitPage finds a longer prefix that fits past a cut whose continuation is long", () => {
  const rows = [1500, 1850, 200, 1200].map((size, index) => ({ id: `r${index}`, title: "a".repeat(size) }));
  const varying = returned => invocation(read, { flags: { cursor: returned === 2 ? "c".repeat(900) : String(returned) } });
  const result = fitPage({ items: rows, total: unknown, more: true, reveal: varying, detail, budget: bytes(8192) });
  assert.equal(result.items.length, 3);
});
test("fitPage renders a few pages, not one per row, when many small rows fit", () => {
  let renders = 0;
  const rows = Array.from({ length: 2000 }, (_, index) => ({ id: index }));
  fitPage({ items: rows, total: unknown, more: true, reveal: next, detail, budget: bytes(32768 * 8), text: value => { renders++; return JSON.stringify(value); } });
  assert.ok(renders < 100, `${renders} renders`);
});
test("fitPage keeps a whole terminal page that fits once the first row is elided for its continuation", () => {
  const rows = [{ id: "r0", title: "a".repeat(3500) }, { id: "r1", title: "b".repeat(3500) }, { id: "r2", title: "c".repeat(100) }];
  const wide = returned => invocation(read, { flags: { cursor: `${returned}-${"x".repeat(700)}` } });
  const render = value => JSON.stringify(value);
  const result = fitPage({ items: rows, total: unknown, more: false, reveal: wide, detail, budget: bytes(8192), text: render });
  assert.equal(result.omission.truncated, false);
  assert.equal(result.items.length, 3);
  assert.equal(result.items[0].elided, true);
});
test("fitPage refuses a text renderer that is not a function", () => {
  assert.throws(() => fitPage({ items: [], total: unknown, more: false, reveal: next, detail, text: "not-a-function" }), TypeError);
});

for (const larger of ["JSON", "text"]) test(`fitPage keeps a nested audit inline when ${larger} limits the page`, async () => {
  const rows = Array.from({ length: 20 }, (_, i) => ({ id: `r${i}`, title: i === 1 ? "😀".repeat(5000) : "finding" }));
  const handle = row => `${row.id}-${"k".repeat(larger === "JSON" ? 1000 : 1)}`;
  const audit = findings => ({
    header: { run: "audit-1" }, findings,
    handles: findings.items.map(row => handle(row.elided ? rows[row.sourceIndex] : row)),
    continuations: findings.omission.truncated ? [renderInvocation(findings.omission.reveal, "records")] : [],
  });
  const text = data => [data.header.run, ...data.findings.items.map(row =>
    `${row.elided ? "withheld" : row.title} ${"=".repeat(larger === "text" ? 1070 : 1)}`), ...data.continuations].join("\n");
  const budget = bytes(8192);
  const command = family.defineCommand({ ...showSpec, path: "audit" }, { examples: binding.examples, handler: async () => ({ default: { run: runner({
    run: async () => {
      const fitted = fitPage({ items: rows, total: unknown, more: false, reveal: next, detail, budget,
        respond: candidate => { const data = audit(candidate); return { data, text: text(data) }; } });
      return { ok: true, data: audit(fitted) };
    }, text,
  }) } }) });
  const cli = createCli({ name: "records", version: "1", family, commands: [command, read, show], contexts: {}, doctor: invocation(read, {}),
    output: { maxBytes: budget, artifacts: { directory: "/artifacts", forbiddenRoots: [] } } });
  const run = format => runForTest(cli, ["audit"], { format, host: createTestHost() });
  const json = await run("json");
  assert.equal(json.exitCode, 0, json.stdout.slice(0, 1000));
  assert.equal(json.envelope.payload.kind, "inline");
  const data = json.envelope.payload.data;
  const kept = data.findings.items.length;
  assert.equal(kept, 3, "keep the longest prefix with room for the protocol reserve");
  assert.equal(data.findings.items[1].sourceIndex, 1);
  assert.deepEqual(data.findings.items[1].reveal, detail(rows[1]));
  assert.deepEqual(data.handles, rows.slice(0, kept).map(handle));
  assert.deepEqual(data.continuations, [renderInvocation(next(kept), "records")]);
  const printed = await run("text");
  assert.equal(printed.stdout, text(data) + "\n");
  assert.deepEqual(printed.artifacts, []);
});

test("a wrapped response must fit even on an empty or one-elision page", () => {
  for (const items of [[], [{ id: "r0" }]]) {
    assert.throws(() => fitPage({ items, total: unknown, more: false, reveal: next, detail, budget: bytes(8192),
      respond: candidate => ({ data: { header: "x".repeat(8192), candidate } }) }), /fit.*budget/i);
  }
});

test("respond with data alone fits the indented rendering of that whole result", () => {
  const items = longRows(20, 1);
  const data = findings => ({ findings, counts: findings.items.map(() => Array(30).fill(1)) });
  const source = { items, total: unknown, more: false, reveal: next, detail, budget: bytes(8192) };
  const fitted = fitPage({ ...source, respond: page => ({ data: data(page) }) });
  assert.ok(fitted.items.length < items.length);
  const compact = fitPage({ ...source, respond: page => ({ data: data(page), text: "" }) });
  assert.equal(compact.items.length, items.length);
  assert.deepEqual(fitted, fitPage({ ...source, respond: page => ({ data: data(page), text: JSON.stringify(data(page), null, 2) }) }));
});
