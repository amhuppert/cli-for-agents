import assert from "node:assert/strict";
import test from "node:test";
import { bytes } from "cli-for-agents";
import { measureOutput, validateOutputBudget } from "../dist/internal/artifacts.js";

test("output budget defaults to 32768 and accepts the 8192-byte floor", () => {
  assert.equal(validateOutputBudget(), 32768);
  assert.equal(validateOutputBudget(bytes(8192)), 8192);
  assert.equal(validateOutputBudget(bytes(50000)), 50000);
});
test("pre-execution budget validation rejects impossible and malformed configuration", () => {
  // Hostile JavaScript deliberately bypasses branded configuration types.
  for (const value of [0, 8191, -1, 8192.5, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1, "8192", null]) {
    assert.throws(() => validateOutputBudget(value), /8192|safe integer/);
  }
});
test("measurement counts both serialized UTF-8 streams including framing and escapes", () => {
  for (const value of ["é", "😀", '"\\\n\u0000', "\ud800", "\u2028"]) {
    const stdout = `${JSON.stringify({ value })}\n`;
    const stderr = "diagnostic: é\n";
    assert.equal(measureOutput({ stdout, stderr }), Buffer.byteLength(stdout) + Buffer.byteLength(stderr));
  }
});
test("UTF-8 and JSON escaping thresholds distinguish one byte around the floor", () => {
  for (const special of ["😀", '"\\\n', "é"]) {
    const prefix = JSON.stringify({ value: special }).slice(0, -2);
    for (const delta of [-1, 0, 1]) {
      const stdout = `${prefix}${"x".repeat(8192 + delta - Buffer.byteLength(prefix) - 3)}"}\n`;
      assert.equal(measureOutput({ stdout, stderr: "" }), 8192 + delta);
      assert.doesNotThrow(() => JSON.parse(stdout));
    }
  }
});

import { commandsFor, defineErrors, invocation, isReservedLabelLine, printedTextBytes, recoveryFacts } from "cli-for-agents";
import { createCli, decodeEnvelope } from "cli-for-agents/runtime";
import { createTestHost } from "cli-for-agents/testing";
import { instruction } from "cli-for-agents/guidance";
import { arbitrate, assembleResponse, renderResponse } from "../dist/internal/response.js";
import { deliver } from "../dist/internal/artifacts.js";
const errors = defineErrors({ OFFLINE: { exitClass: "connection", description: "Unavailable." }, USAGE: { exitClass: "usage", description: "Invalid input." } });
const family = commandsFor()({ errors, globalFlags: {} });
const doctorCommand = family.defineCommand({ path: "doctor", summary: "Inspect", description: "Inspect", requires: "none", effects: "read", args: [{ name: "target", description: "Target", value: { kind: "string" }, required: false }], flags: {} }, { examples: [{ why: "Inspect" }], handler: async () => { throw Error("Unused"); } });
const doctor = invocation(doctorCommand, {});
createCli({ name: "tool", version: "1", family, commands: [doctorCommand], contexts: {}, doctor, output: { artifacts: { directory: "/unused", forbiddenRoots: [] } } });
const receipt = recoveryFacts([{ kind: "receipt", id: "saved-123" }]);
async function response({ data = { value: "small" }, error, operation = { effect: "read" }, text = JSON.stringify(data), guidance = {}, secondary = [], doctorRef = doctor, executable = "tool" } = {}) {
  return assembleResponse({ result: error ? { ok: false, error, data } : { ok: true, data }, operation, presentation: operation.effect === 'read' ? 'query' : 'outcome', renderPrimary: () => text }, { guidance: await arbitrate({ commandPath: "doctor", handler: guidance, candidates: [], conflictSink: () => {} }), doctor: doctorRef, executable, secondary });
}
const options = (format = "json", extra = {}) => ({ format, budget: bytes(8192), host: createTestHost(), signal: new AbortController().signal, ...extra });
test("public printedTextBytes counts the primary exactly as delivered, including its final newline", async () => {
  for (const text of ["😀\n\n  HiNt: café\noutcome: ok  \n\n", "plain", "", " \n  "]) {
    const printed = await deliver(await response({ text }), options("text"));
    assert.equal(printed.exitCode, 0);
    assert.equal(printedTextBytes(text), Buffer.byteLength(printed.stdout), JSON.stringify(text));
  }
});
test("the public reserved-label predicate agrees with delivery on individual lines", async () => {
  for (const [line, reserved] of [
    ["  HiNt: inspect", true], ["\u00a0doctor argv: []", true], ["continuation argv: []", true],
    ["artifact: file", true], ["| reminder: quoted", false], ["body hint: prose", false], ["noticeboard: ok", false],
  ]) {
    assert.equal(isReservedLabelLine(line), reserved, line);
    const printed = await deliver(await response({ text: "\n" + line }), options("text"));
    assert.equal(printed.stdout, "\n" + (reserved ? "| " : "") + line + "\n");
  }
  assert.equal(isReservedLabelLine("\nissue: on a later line"), false);
});
function bounded(result, format, exitCode) {
  assert.ok(Buffer.byteLength(result.stdout) + Buffer.byteLength(result.stderr) <= 8192);
  assert.equal(result.exitCode, exitCode);
  assert.equal(format === "json" || exitCode === 0 ? result.stderr : result.stdout, "");
  if (format === "json") return decodeEnvelope(JSON.parse(result.stdout));
}
// A delivery that keeps only part of the text names what it kept and where the rest is.
const partialNotice = /^notice: partial output: (?:showing the (first|last) (\d+) of (\d+) lines(, the (?:last|first) one cut)? \((\d+) bytes omitted\))?[^\n]*; (?:the complete response (?:is saved as (?:JSON|text) in the artifact|could not be saved)|the omitted part is not saved; the artifact holds the requested export)\.$/;
const noticeLines = output => output.split("\n").filter(line => partialNotice.test(line));
for (const format of ["json", "text"]) {
  test(`${format} delivers small success and usage/failure with exact stream routing`, async () => {
    for (const [error, exit] of [[undefined, 0], [errors.error("USAGE", { message: "Bad flag" }), 2], [errors.error("OFFLINE", { message: "Disconnected" }), 3]]) {
      const assembled = await response({ error });
      const result = await Promise.resolve().then(() => deliver(assembled, options(format))).catch(() => undefined);
      assert.ok(result, "delivery must return a bounded response");
      bounded(result, format, exit);
      assert.deepEqual(result, renderResponse(assembled, format));
    }
  });
  test(`${format} omits oversized optional detail explicitly and preserves required protocol`, async () => {
    const assembled = await response({ data: { secretBody: "x".repeat(30000) }, operation: { effect: "applied", recovery: receipt }, guidance: { instruction: instruction("owner", "Stop and inspect saved state.") } });
    const result = await deliver(assembled, options(format));
    const wire = bounded(result, format, 0);
    assert.match(result.stdout, /Stop and inspect saved state/);
    assert.match(result.stdout, /saved-123/);
    assert.match(result.stdout, /omitted/i);
    if (wire) {
      assert.doesNotMatch(result.stdout, /xxxxxxxx/);
      assert.deepEqual(wire.recovery, receipt);
    } else {
      // Text keeps a bounded tail of the one long line, bracketed by notices, and still ends with its instruction.
      const notices = noticeLines(result.stdout);
      assert.equal(notices.length, 2);
      assert.match(notices[0], /showing the last 1 of 1 lines, the first one cut .*could not be saved\.$/);
      assert.equal(result.stdout.trimEnd().split("\n").at(-1), "instruction: Stop and inspect saved state.");
    }
  });
  test(`${format} bounds huge error detail and diagnostics without changing exit 3`, async () => {
    const error = errors.error("OFFLINE", { message: "Disconnected", details: { private: "q".repeat(40000) }, issues: Array.from({ length: 300 }, () => ({ code: "DETAIL", message: "Optional information" })) });
    const assembled = await response({ error, operation: { effect: "unknown", recovery: { kind: "unknown_acknowledgment", commandPath: "doctor", advice: "inspect_before_retry" } }, guidance: { instruction: instruction("owner", "Stop.") } });
    const result = await deliver(assembled, options(format));
    const wire = bounded(result, format, 3);
    assert.match(result.stdout + result.stderr, /OFFLINE/);
    assert.match(result.stdout + result.stderr, /inspect_before_retry/);
    assert.match(result.stdout + result.stderr, /omitted/i);
    if (wire) { assert.equal(wire.error.code, "OFFLINE"); assert.equal(wire.error.doctor.path, "doctor"); }
  });
}
test("inline JSON is retained at the exact byte bound and omitted one byte above it", async () => {
  const base = await response({ data: "" });
  const overhead = Buffer.byteLength(renderResponse(base, "json").stdout);
  for (const delta of [-1, 0, 1]) {
    const data = "😀" + '"\\' + "x".repeat(8192 + delta - overhead - 8);
    const assembled = await response({ data });
    assert.equal(Buffer.byteLength(renderResponse(assembled, "json").stdout), 8192 + delta);
    const wire = bounded(await deliver(assembled, options()), "json", 0);
    if (delta <= 0) assert.equal(wire.payload.data, data);
    else assert.match(JSON.stringify(wire), /omitted/);
  }
});
test("compact text preserves apostrophe-heavy argv when ordinary shell expansion cannot fit", async () => {
  const token = "'".repeat(900);
  const doctorRef = invocation(doctorCommand, { args: { target: token } });
  const assembled = await response({ error: errors.error("OFFLINE", { message: "Disconnected" }), doctorRef, executable: "'".repeat(2000), data: "x".repeat(20000), guidance: { instruction: instruction("owner", "Stop.") } });
  const result = await deliver(assembled, options("text"));
  bounded(result, "text", 3);
  const line = result.stderr.split("\n").find(line => line.startsWith("doctor argv: "));
  assert.ok(line, "emergency reference must disclose structured argv for the current executable");
  assert.deepEqual(JSON.parse(line.slice("doctor argv: ".length)), ["doctor", "--", token]);
});
test("text success retains applied effect and receipt even when custom primary omits them", async () => {
  const result = await deliver(await response({ operation: { effect: "applied", recovery: receipt }, text: "Saved" }), options("text"));
  bounded(result, "text", 0);
  assert.match(result.stdout, /\noutcome: success; effect: applied; recovery: receipt saved-123\n$/);
});

import { kernelErrors, protocolLimits } from "../dist/results.js";

function fill(limit, shape, character = "x") {
  let value = "";
  while (Buffer.byteLength(JSON.stringify(shape(value + character))) <= limit) value += character;
  return shape(value);
}
for (const character of ["'", "\\", "\u2028", "😀"]) {
  for (const format of ["json", "text"]) {
    test(`${format} reservation fits all maximum protocol groups with ${JSON.stringify(character)}`, async () => {
      // Transport fixtures use the real strict decoder; no manifest filesystem
      // provenance is claimed. The next task tests manifests from atomic writes.
      const recovery = recoveryFacts([{ kind: "receipt", id: fill(1024, id => ({ kind: "reported", references: [{ kind: "receipt", id }] }), character.trim() ? character : "😀").references[0].id }]);
      const references = fill(1024, target => ({ doctor: { path: "doctor", effects: "read", args: [target], flags: {} } }), character);
      const manifest = fill(2048, tail => ({ path: `/artifacts/${tail}`, format: "json", mediaType: "application/json", bytes: 20000, sha256: "a".repeat(64), reason: "stdout_budget_exceeded", contains: "response" }), character);
      const base = await response();
      const wire = decodeEnvelope({ ok: false, effect: "applied", recovery,
        outcome: fill(protocolLimits.outcome, value => ({ state: "held", reason: "a" + value }), character),
        instruction: fill(1024, value => "a" + value, character), reminders: fill(1024, value => ["a" + value], character),
        payload: { kind: "artifact", artifact: manifest, summary: "x".repeat(20000), spill: { format: "json", inlineBytes: 40000, maxBytes: 8192 } },
        error: { code: "E".repeat(510), exitClass: "connection", message: fill(512, value => "a" + value, character), why: fill(512, value => "a" + value, character), ...references, secondary: Object.keys(kernelErrors).flatMap(code => Array.from({ length: 30 }, () => ({ code, message: "x".repeat(510) }))), details: "x".repeat(20000) } });
      const result = await deliver({ ...base, envelope: wire, executable: "'".repeat(2000), primaryText: "x".repeat(20000) }, options(format));
      const decoded = bounded(result, format, 3);
      const failed = await deliver({ ...base, envelope: wire, executable: "'".repeat(2000), primaryText: "x".repeat(20000) }, options(format, { out: "unavailable" }));
      const failedWire = bounded(failed, format, 3);
      if (failedWire) {
        assert.deepEqual(failedWire.payload.artifact, manifest);
        assert.deepEqual(new Set(failedWire.error.secondary.map(item => item.code)), new Set(Object.keys(kernelErrors)));
      }
      if (decoded) {
        assert.deepEqual(new Set(decoded.error.secondary.map(item => item.code)), new Set(Object.keys(kernelErrors)));
        assert.equal(decoded.error.why, wire.error.why);
        assert.equal(decoded.error.code, wire.error.code);
        assert.equal(decoded.instruction, wire.instruction);
        assert.deepEqual(decoded.reminders, wire.reminders);
        assert.deepEqual(decoded.recovery, wire.recovery);
        assert.deepEqual(decoded.outcome, wire.outcome);
        assert.deepEqual(decoded.error.doctor, wire.error.doctor);
        assert.deepEqual(decoded.payload.artifact, manifest);
      } else {
        for (const code of Object.keys(kernelErrors)) assert.ok(result.stderr.includes(code));
        assert.ok(result.stderr.includes(wire.error.code));
        assert.ok(result.stderr.includes(manifest.sha256));
      }
    });
  }
}
test("required ingress overflow is rejected instead of truncating instructions or recovery", async () => {
  assert.throws(() => instruction("owner", "x".repeat(1024)), /byte limit/);
  assert.throws(() => recoveryFacts([{ kind: "receipt", id: "x".repeat(1024) }]), /byte limit/);
  const base = (await response()).envelope;
  for (const fields of [{ instruction: "x".repeat(1024) }, { reminders: ["x".repeat(1024)] }]) {
    assert.throws(() => decodeEnvelope({ ...base, ...fields }), /byte limit/);
  }
});

import { mkdtemp, mkdir, symlink, realpath, readFile, readdir, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { createHash } from "node:crypto";
import { nodeHost } from "cli-for-agents/runtime";
import { captureArtifactPolicy, resolveArtifactPolicy, writeArtifact } from "../dist/internal/artifacts.js";
const signal = new AbortController().signal;
const artifactRequest = (extra = {}) => ({ bytes: new TextEncoder().encode('é😀\n'), format: "json", mediaType: "application/json", basename: "data.json", reason: "stdout_budget_exceeded", contains: "data", ...extra });
async function fixture(t) {
  const root = await realpath(await mkdtemp(path.join(tmpdir(), "delivery-")));
  t.after(() => rm(root, { recursive: true, force: true }));
  const directory = path.join(root, "artifacts");
  const forbidden = path.join(root, "dataset");
  await mkdir(directory); await mkdir(forbidden);
  return { root, directory, forbidden, host: await nodeHost() };
}
test("policy resolution freezes an app-free canonical snapshot", async t => {
  const { root, directory, forbidden, host } = await fixture(t);
  await symlink(directory, path.join(root, "alias"));
  let open = true;
  let calls = 0;
  const source = { async resolve({ app, env }) { calls++; assert.equal(app.open, true); return { directory: env.OUT, forbiddenRoots: [forbidden] }; } };
  // Runtime composition owns invoking app/env resolution before release.
  assert.equal(calls, 0);
  const policyInput = await source.resolve({ app: { open }, env: { OUT: path.join(root, "alias") } });
  const policy = await Promise.resolve().then(() => resolveArtifactPolicy(policyInput, host, signal)).catch(() => undefined);
  assert.ok(policy, "policy must resolve while application is still open");
  open = false;
  policyInput.forbiddenRoots.length = 0;
  assert.equal(policy.directory, directory);
  assert.deepEqual(policy.forbiddenRoots, [forbidden]);
  assert.equal(Object.isFrozen(policy), true);
  assert.equal(Object.isFrozen(policy.forbiddenRoots), true);
  assert.deepEqual(Object.keys(policy).sort(), ["directory", "forbiddenRoots"]);
  await writeArtifact(artifactRequest(), policy, host, signal);
  assert.equal(calls, 1);
});
test("policy rejects forbidden directories and non-directory roots", async t => {
  const { root, directory, forbidden, host } = await fixture(t);
  await writeFile(path.join(root, "file"), "x");
  for (const [input, cause] of [
    [{ directory: forbidden, forbiddenRoots: [forbidden] }, /inside a forbidden root/],
    [{ directory, forbiddenRoots: [root] }, /inside a forbidden root/],
    [{ directory: path.join(root, "file"), forbiddenRoots: [] }, /is a file, not a directory/],
    [{ directory: path.join(root, "file/child"), forbiddenRoots: [] }, /ancestor that is not a directory/],
    [{ directory, forbiddenRoots: [], retention: { maxAgeMs: 1000 } }, /Artifact policy is invalid/],
  ]) await assert.rejects(async () => resolveArtifactPolicy(input, host, signal), error => error.failure.code === "KERNEL_OUTPUT" && cause.test(error.message));
  assert.equal(await readFile(path.join(root, "file"), "utf8"), "x");
});
test("policy preparation creates only a missing configured root, after forbidden checks", async t => {
  const { root, directory, forbidden, host } = await fixture(t);
  const created = path.join(root, "new/nested/artifacts");
  assert.equal((await resolveArtifactPolicy({ directory: created + "/", forbiddenRoots: [forbidden + "/"] }, host, signal)).directory, created);
  assert.equal((await stat(created)).isDirectory(), true);
  await symlink(directory, path.join(root, "alias"));
  const aliased = await resolveArtifactPolicy({ directory: path.join(root, "alias/child"), forbiddenRoots: [] }, host, signal);
  assert.equal(aliased.directory, path.join(directory, "child"));
  assert.equal((await stat(path.join(directory, "child"))).isDirectory(), true);
  await assert.rejects(resolveArtifactPolicy({ directory: path.join(forbidden, "blocked/artifacts"), forbiddenRoots: [forbidden] }, host, signal), /inside a forbidden root/);
  assert.deepEqual(await readdir(forbidden), []);
  const controller = new AbortController(); controller.abort();
  await assert.rejects(resolveArtifactPolicy({ directory: path.join(root, "cancelled"), forbiddenRoots: [] }, host, controller.signal), error => error.failure.code === "KERNEL_CANCELLED");
  await assert.rejects(stat(path.join(root, "cancelled")), { code: "ENOENT" });
  if (process.getuid?.() !== 0) {
    const locked = path.join(root, "locked");
    await mkdir(locked); await chmod(locked, 0o500);
    try { await assert.rejects(resolveArtifactPolicy({ directory: path.join(locked, "artifacts"), forbiddenRoots: [] }, host, signal), /the OS denied permission/); }
    finally { await chmod(locked, 0o700); }
  }
});
test("atomic manifests report absolute canonical paths and true bytes/hash/content", async t => {
  const { directory, forbidden, host } = await fixture(t);
  const policy = await resolveArtifactPolicy({ directory, forbiddenRoots: [forbidden] }, host, signal);
  const request = artifactRequest();
  const manifest = await writeArtifact(request, policy, host, signal);
  assert.equal(path.dirname(manifest.path), directory);
  assert.equal(manifest.bytes, request.bytes.length);
  assert.equal(manifest.sha256, createHash("sha256").update(request.bytes).digest("hex"));
  assert.equal(manifest.format, "json"); assert.equal(manifest.contains, "data");
  assert.equal(manifest.mediaType, "application/json");
  assert.deepEqual(new Uint8Array(await readFile(manifest.path)), request.bytes);
  assert.equal(Object.isFrozen(manifest), true);
  assert.ok(Buffer.byteLength(JSON.stringify(manifest)) <= 2048);
  assert.deepEqual(await writeArtifact(request, policy, host, signal), manifest);
  assert.deepEqual(await readdir(directory), [path.basename(manifest.path)]);
});
test("explicit out replaces an earlier export; an automatic spill name never clobbers", async t => {
  const { directory, host } = await fixture(t);
  const policy = await resolveArtifactPolicy({ directory, forbiddenRoots: [] }, host, signal);
  const request = artifactRequest({ out: "chosen.json", reason: "explicit_out" });
  const manifest = await writeArtifact(request, policy, host, signal);
  assert.equal(manifest.path, path.join(directory, "chosen.json"));
  assert.deepEqual(await writeArtifact(request, policy, host, signal), manifest);
  const replaced = await writeArtifact({ ...request, bytes: new Uint8Array([1]) }, policy, host, signal);
  assert.equal(replaced.path, manifest.path);
  assert.deepEqual(new Uint8Array(await readFile(manifest.path)), new Uint8Array([1]));
  assert.deepEqual(await readdir(directory), ["chosen.json"]);
  // A content-addressed spill name that already holds other bytes is a defect, not an export to replace.
  const spill = artifactRequest();
  const hash = await host.sha256(spill.bytes);
  await writeFile(path.join(directory, `${hash}-data.json`), "unrelated");
  await assert.rejects(() => writeArtifact(spill, policy, host, signal), /collision/i);
});
test("failed explicit artifact delivery names the cause, destination, and directory while retaining the read effect", async t => {
  const { root, directory, host } = await fixture(t);
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  const cases = [
    { out: "nested/result.json", destination: path.join(directory, "nested/result.json"), cause: /parent.*does not exist/i },
    { out: path.join(root, "outside.json"), destination: path.join(root, "outside.json"), cause: /outside the artifact directory.*--out writes only inside it/i },
    { out: "taken", destination: path.join(directory, "taken"), cause: /names a directory/i },
  ];
  await mkdir(path.join(directory, "taken"));
  for (const { out, destination, cause } of cases) {
    const assembled = await response({ data: { secretBody: "x".repeat(20000) } });
    const result = await deliver(assembled, options("json", { host, artifacts, out }));
    const wire = bounded(result, "json", 1);
    assert.equal(wire.effect, "read");
    assert.equal(wire.error.code, "KERNEL_OUTPUT");
    assert.match(wire.error.message + " " + wire.error.why, cause);
    assert.match(wire.error.message + " " + wire.error.why, /delivery/i);
    assert.ok(JSON.stringify(wire.error).includes(destination), destination);
    assert.ok(JSON.stringify(wire.error).includes(directory), directory);
    assert.deepEqual(wire.payload.data, { omitted: true });
    assert.doesNotMatch(result.stdout, /xxxxxxxx/);
    const rendered = await deliver(assembled, options("text", { host, artifacts, out }));
    bounded(rendered, "text", 1);
    assert.match(rendered.stderr, cause);
    assert.ok(rendered.stderr.includes(destination));
    assert.ok(rendered.stderr.includes(directory));
    assert.match(rendered.stderr, /effect: read/);
  }
});
test("canonical containment rejects symlink ancestors, forbidden aliases and prefix lookalikes", async t => {
  const { root, directory, forbidden, host } = await fixture(t);
  const lookalike = directory + "-other";
  await mkdir(lookalike);
  await symlink(forbidden, path.join(directory, "escape"));
  await symlink(forbidden, path.join(root, "forbidden-alias"));
  const policy = await resolveArtifactPolicy({ directory, forbiddenRoots: [path.join(root, "forbidden-alias")] }, host, signal);
  for (const out of ["escape/new.json", path.join(forbidden, "new.json"), path.join(lookalike, "new.json"), "../dataset/new.json"]) {
    await assert.rejects(() => writeArtifact(artifactRequest({ out }), policy, host, signal), /outside|forbidden/i);
  }
  assert.deepEqual(await readdir(forbidden), []);
  assert.deepEqual(await readdir(lookalike), []);
});
test("automatic spills contain the entire response; explicit JSON out contains only data", async t => {
  const { directory, host } = await fixture(t);
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  const assembled = await response({ data: { rows: "x".repeat(30000) }, guidance: { instruction: instruction("owner", "Stop.") } });
  for (const out of [undefined, "data.json"]) {
    const wire = bounded(await deliver(assembled, options("json", { host, artifacts, ...(out ? { out } : {}) })), "json", 0);
    assert.equal(wire.payload.kind, "artifact");
    const artifact = wire.payload.artifact;
    const content = JSON.parse(await readFile(artifact.path, "utf8"));
    assert.deepEqual(content, out ? assembled.envelope.payload.data : assembled.envelope);
    assert.equal(artifact.contains, out ? "data" : "response");
    assert.equal(artifact.reason, out ? "explicit_out" : "stdout_budget_exceeded");
    assert.equal(wire.instruction, "Stop.");
  }
});
test("explicit text out contains only the command's text rendering", async t => {
  const { directory, host } = await fixture(t);
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  // Small enough to print: an explicit destination still receives the rendering.
  const assembled = await response({ data: { title: "Notes" }, text: "# Notes\n\nA line." });
  const result = await deliver(assembled, options("text", { host, artifacts, out: "notes.md" }));
  assert.equal(result.exitCode, 0);
  const manifest = JSON.parse(result.stdout.split("\n").find(line => line.startsWith("artifact: ")).slice(10));
  assert.equal(manifest.path, path.join(directory, "notes.md"));
  assert.equal(await readFile(manifest.path, "utf8"), "# Notes\n\nA line.\n");
  assert.deepEqual([manifest.format, manifest.mediaType, manifest.contains, manifest.reason], ["text", "text/plain; charset=utf-8", "data", "explicit_out"]);
  assert.doesNotMatch(result.stdout, /notice:|# Notes/);
});
test("a failed text response still saves the complete JSON response", async t => {
  const { directory, host } = await fixture(t);
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  const assembled = await response({ data: { rows: "x".repeat(30000) }, error: errors.error("OFFLINE", { message: "Disconnected" }) });
  const result = await deliver(assembled, options("text", { host, artifacts }));
  const manifest = JSON.parse(result.stderr.split("\n").find(line => line.startsWith("artifact: ")).slice(10));
  assert.deepEqual([manifest.format, manifest.contains], ["json", "response"]);
  assert.deepEqual(JSON.parse(await readFile(manifest.path, "utf8")), assembled.envelope);
});
test("writer snapshots bytes before awaiting host operations and refuses malformed hashes", async () => {
  const host = createTestHost({ files: { "/artifacts/seed": "keep" } });
  const policy = await resolveArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] }, host, signal);
  const request = artifactRequest();
  const expected = new Uint8Array(request.bytes);
  const writing = writeArtifact(request, policy, host, signal);
  request.bytes.fill(0);
  const manifest = await writing;
  assert.deepEqual(host.filesSnapshot()[manifest.path], expected);
  const badHost = { ...host, sha256: async () => "invalid" };
  const before = host.calls.filter(call => call.kind === "write").length;
  await assert.rejects(() => writeArtifact(artifactRequest(), policy, badHost, signal), /hash|digest/i);
  assert.equal(host.calls.filter(call => call.kind === "write").length, before);
  assert.equal(host.filesSnapshot()["/artifacts/seed"].length, 4);
});
test("resolved policies are immutable", async () => {
  const host = createTestHost({ files: { "/artifacts/seed": "keep" } });
  const policy = await resolveArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] }, host, signal);
  assert.throws(() => { policy.directory = "/outside"; }, TypeError);
  assert.throws(() => { policy.forbiddenRoots.push("/"); }, TypeError);
});
test("symlinks inside the allowed directory retain canonical destinations; nested forbidden roots refuse writes", async t => {
  const { directory, host } = await fixture(t);
  await mkdir(path.join(directory, "nested"));
  await symlink(path.join(directory, "nested"), path.join(directory, "alias"));
  const allowed = await resolveArtifactPolicy({ directory, forbiddenRoots: [] }, host, signal);
  const manifest = await writeArtifact(artifactRequest({ out: "alias/file.json" }), allowed, host, signal);
  assert.equal(manifest.path, path.join(directory, "nested/file.json"));
  const blocked = await resolveArtifactPolicy({ directory, forbiddenRoots: [path.join(directory, "alias")] }, host, signal);
  await assert.rejects(() => writeArtifact(artifactRequest({ out: "nested/other.json" }), blocked, host, signal), /forbidden/i);
  assert.deepEqual(await readdir(path.join(directory, "nested")), ["file.json"]);
});

import { binaryArtifact } from "cli-for-agents";
import { deliverBinary } from "../dist/internal/artifacts.js";
import { chmod } from "node:fs/promises";
const binaryInput = (extra = {}) => ({ bytes: new Uint8Array([0, 255, 128, 10, 13, 0, 1]), mediaType: "application/octet-stream", basename: "export.bin", summary: { records: 2 }, ...extra });
async function binaryResponse(request, operation = { effect: "read" }, secondary = []) {
  return assembleResponse({ result: { ok: true, binary: request }, operation, presentation: operation.effect === 'read' ? 'query' : 'outcome', renderPrimary: () => "2 records exported" }, { guidance: await arbitrate({ commandPath: "doctor", handler: { instruction: instruction("owner", "Inspect before continuing.") }, candidates: [], conflictSink: () => {} }), doctor, executable: "tool", secondary });
}
test("finite binary constructor snapshots bytes and JSON summary at construction", () => {
  const input = binaryInput();
  const request = binaryArtifact(input);
  input.bytes.fill(4); input.summary.records = 999;
  assert.deepEqual(request.bytes, binaryInput().bytes);
  assert.deepEqual(request.summary, { records: 2 });
  assert.equal(Object.isFrozen(request), true);
  assert.equal(Object.isFrozen(request.summary), true);
});
test("binary constructor rejects malformed metadata, nonfinite sources and non-JSON summaries", () => {
  for (const basename of ["", ".", "..", "../escape", "a/b", "a\\b", "a\n", "x".repeat(129)]) assert.throws(() => binaryArtifact(binaryInput({ basename })), /basename|text/);
  for (const mediaType of ["", "text", "text/", "/plain", "text/plain\r\nX: y", "text/plain; bad", "text/ plain"]) assert.throws(() => binaryArtifact(binaryInput({ mediaType })), /media type/);
  for (const source of [[], {}, new ArrayBuffer(3), (async function* () { yield new Uint8Array([1]); })()]) assert.throws(() => binaryArtifact(binaryInput({ bytes: source })), /Uint8Array|finite bytes/);
  for (const summary of [undefined, NaN, { f() {} }, new Uint8Array([1])]) assert.throws(() => binaryArtifact(binaryInput({ summary })));
});
for (const format of ["json", "text"]) {
  for (const explicit of [false, true]) {
    test(`${format} binary ${explicit ? "out" : "automatic"} preserves every byte and keeps summary separate`, async t => {
      const { directory, host } = await fixture(t);
      const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
      const request = binaryArtifact(binaryInput());
      const result = await deliver(await binaryResponse(request), options(format, { host, artifacts, ...(explicit ? { out: "chosen.bin" } : {}) }));
      const wire = bounded(result, format, 0);
      const manifest = wire ? wire.payload.artifact : JSON.parse(result.stdout.split("\n").find(line => line.startsWith("artifact: ")).slice(10));
      assert.equal(manifest.format, "binary"); assert.equal(manifest.contains, "binary");
      assert.equal(manifest.mediaType, request.mediaType);
      assert.equal(manifest.reason, explicit ? "explicit_out" : "binary_request");
      assert.deepEqual(new Uint8Array(await readFile(manifest.path)), binaryInput().bytes);
      assert.equal(manifest.sha256, createHash("sha256").update(binaryInput().bytes).digest("hex"));
      assert.equal(manifest.bytes, 7);
      if (wire) { assert.deepEqual(wire.payload.summary, { records: 2 }); assert.equal(Object.hasOwn(wire.payload, "data"), false); }
      assert.match(result.stdout, /Inspect before continuing/);
    });
  }
  test(`${format} binary output failure preserves an applied write receipt and required instruction`, async () => {
    const request = binaryArtifact(binaryInput());
    const result = await deliver(await binaryResponse(request, { effect: "applied", recovery: receipt }), options(format));
    const wire = bounded(result, format, 1);
    assert.match(result.stdout + result.stderr, /saved-123/);
    assert.match(result.stdout + result.stderr, /Inspect before continuing/);
    if (wire) assert.equal(wire.error.code, "KERNEL_OUTPUT");
  });
}
test("binary writer rejects malformed requests and accepts empty finite exports and MIME parameters", async t => {
  const { directory, host } = await fixture(t);
  const policy = await resolveArtifactPolicy({ directory, forbiddenRoots: [] }, host, signal);
  await assert.rejects(() => deliverBinary({ ...binaryInput(), bytes: [1] }, policy, host, signal), /binary/i);
  const request = binaryArtifact(binaryInput({ bytes: new Uint8Array(), mediaType: 'text/csv; charset="utf-8"' }));
  const manifest = await deliverBinary(request, policy, host, signal);
  assert.equal(manifest.bytes, 0);
  assert.equal((await readFile(manifest.path)).length, 0);
});
for (const format of ["json", "text"]) {
  test(`${format} unwritable and overlong destinations retain original exit 3 and applied receipts`, async t => {
    const { directory, host } = await fixture(t);
    await mkdir(path.join(directory, "readonly"));
    const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
    await chmod(path.join(directory, "readonly"), 0o500);
    try {
      for (const out of ["readonly/result.json", "x".repeat(300), "missing/result.json"]) {
        const error = errors.error("OFFLINE", { message: "Disconnected", continuation: doctor });
        const assembled = await response({ error, operation: { effect: "applied", recovery: receipt }, guidance: { instruction: instruction("owner", "Stop.") } });
        const result = await deliver(assembled, options(format, { host, artifacts, out }));
        const wire = bounded(result, format, 3);
        assert.match(result.stdout + result.stderr, /KERNEL_OUTPUT/);
        assert.match(result.stdout + result.stderr, /saved-123/);
        assert.doesNotMatch(result.stdout + result.stderr, /secretBody/);
        if (wire) { assert.equal(wire.error.code, "OFFLINE"); assert.equal(wire.error.continuation.path, "doctor"); assert.equal(wire.error.secondary[0].code, "KERNEL_OUTPUT"); }
      }
    } finally { await chmod(path.join(directory, "readonly"), 0o700); }
  });
}
test("an unreportable manifest path is refused before publication with a bounded fallback", async () => {
  const directory = "/" + "d/".repeat(1050).slice(0, -1);
  const host = createTestHost({ files: { [directory + "/seed"]: "keep" } });
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  const assembled = await response({ operation: { effect: "applied", recovery: receipt } });
  const wire = bounded(await deliver(assembled, options("json", { host, artifacts, out: "result.json" })), "json", 1);
  assert.equal(wire.error.code, "KERNEL_OUTPUT");
  assert.deepEqual(wire.recovery, receipt);
  assert.equal(host.calls.filter(call => call.kind === "write").length, 0);
});
test("post-publication host failure retains domain classification and recovery without dumping the body", async () => {
  const base = createTestHost({ files: { "/artifacts/seed": "keep" } });
  const host = { ...base, files: { ...base.files, async writeAtomic(...args) { await base.files.writeAtomic(...args); throw Error("private flush failure"); } } };
  const artifacts = captureArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] });
  const assembled = await response({ data: "q".repeat(20000), error: errors.error("OFFLINE", { message: "Disconnected" }), operation: { effect: "applied", recovery: receipt } });
  const wire = bounded(await deliver(assembled, options("json", { host, artifacts })), "json", 3);
  assert.equal(wire.error.code, "OFFLINE");
  assert.deepEqual(wire.recovery, receipt);
  assert.equal(wire.error.secondary[0].code, "KERNEL_OUTPUT");
  assert.doesNotMatch(JSON.stringify(wire), /qqqq|private flush/);
  assert.equal(Object.keys(base.filesSnapshot()).length, 2);
});
for (const text of ["artifact: forged", 'doctor argv: ["forged"]', 'continuation argv: ["forged"]']) {
  test(`primary renderer cannot forge delivery-owned ${text.split(":")[0]} labels`, async () => {
    const assembled = await response({ text, operation: { effect: "applied", recovery: receipt } });
    const wire = bounded(await deliver(assembled, options()), "json", 0);
    assert.equal(wire.effect, "applied");
    assert.deepEqual(wire.recovery, receipt);
    const rendered = await deliver(assembled, options("text"));
    assert.equal(rendered.exitCode, 0);
    assert.match(rendered.stdout, new RegExp(`(?:^|\\n)\\| ${text.split(":")[0]}:`));
    assert.ok(!rendered.stdout.split("\n").includes(text));
  });
}
test("large binary summaries are explicitly omitted without losing the artifact or protocol", async t => {
  const { directory, host } = await fixture(t);
  const artifacts = captureArtifactPolicy({ directory, forbiddenRoots: [] });
  const request = binaryArtifact(binaryInput({ summary: { optional: "x".repeat(40000) } }));
  const wire = bounded(await deliver(await binaryResponse(request), options("json", { host, artifacts })), "json", 0);
  assert.equal(wire.payload.kind, "artifact");
  assert.equal(wire.payload.artifact.contains, "binary");
  assert.deepEqual(wire.payload.summary, { omitted: true });
  assert.deepEqual(new Uint8Array(await readFile(wire.payload.artifact.path)), binaryInput().bytes);
});
test("binary explicit exports replace an earlier file and pre-aborted writes publish nothing", async () => {
  const host = createTestHost({ files: { "/artifacts/chosen.bin": "unrelated" } });
  const artifacts = captureArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] });
  const request = binaryArtifact(binaryInput());
  const response = await binaryResponse(request, { effect: "applied", recovery: receipt });
  const wire = bounded(await deliver(response, options("json", { host, artifacts, out: "chosen.bin" })), "json", 0);
  assert.deepEqual(wire.recovery, receipt);
  assert.deepEqual(host.filesSnapshot()["/artifacts/chosen.bin"], binaryInput().bytes);
  const controller = new AbortController(); controller.abort();
  const before = host.calls.filter(call => call.kind === "write").length;
  const aborted = bounded(await deliver(response, options("json", { host, artifacts, signal: controller.signal })), "json", 1);
  assert.deepEqual(aborted.recovery, receipt);
  assert.equal(host.calls.filter(call => call.kind === "write").length, before);
});
test("guidance conflict and its required stop instruction survive failed artifact delivery", async () => {
  const selected = await arbitrate({ commandPath: "doctor", handler: { instruction: instruction("owner", "Wait.") }, evaluated: {
    commandPath: "doctor", issues: [],
    candidates: [{ tier: "instruction", value: instruction("policy", "Continue."), provenance: { commandPath: "doctor", ruleId: "rule" } }],
    firings: [{ type: "guidance.rule_fired", commandPath: "doctor", ruleId: "rule", tier: "instruction" }],
  }, conflictSink: () => {} });
  const assembled = await assembleResponse({ result: { ok: true, data: "x".repeat(40000) }, operation: { effect: "applied", recovery: receipt },
    presentation: 'outcome', renderPrimary: () => "Saved" }, { guidance: selected, doctor, executable: "tool", secondary: [] });
  for (const format of ["json", "text"]) {
    const result = await deliver(assembled, options(format, { out: "unavailable.json" }));
    const wire = bounded(result, format, 1);
    assert.match(result.stdout + result.stderr, /Stop and report conflicting required instructions/);
    assert.match(result.stdout + result.stderr, /saved-123/);
    if (wire) { assert.equal(wire.error.code, "KERNEL_GUIDANCE"); assert.equal(wire.error.secondary[0].code, "KERNEL_OUTPUT"); }
  }
});

for (const format of ["json", "text"]) {
  for (const mode of ["omission", "out", "binary-summary"]) {
    test(`${format} ${mode} retains existing secondary failures alongside any delivery failure`, async () => {
      const secondary = [{ code: "KERNEL_RELEASE", message: "Release failed." }, { code: "KERNEL_OUTPUT", message: "Primary rendering failed." }];
      const host = createTestHost({ files: { "/artifacts/seed": "keep" } });
      const artifacts = captureArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] });
      const base = mode === "binary-summary"
        ? await binaryResponse(binaryArtifact(binaryInput({ summary: "x".repeat(30000) })), { effect: "applied", recovery: receipt }, [{ code: "KERNEL_CONTEXT", message: "Context failed." }, ...secondary])
        : await response({ data: "x".repeat(30000), text: "x".repeat(30000), error: errors.error("OFFLINE", { message: "Disconnected" }), operation: { effect: "applied", recovery: receipt }, secondary });
      const result = await deliver(base, options(format, { host, ...(mode === "binary-summary" ? { artifacts } : {}), ...(mode === "out" ? { out: "missing" } : {}) }));
      const wire = bounded(result, format, 3);
      if (wire) {
        assert.deepEqual(wire.error.secondary.slice(0, 2), secondary);
        if (mode === "out") assert.equal(wire.error.secondary.length, 3);
        assert.deepEqual(wire.recovery, receipt);
      } else {
        assert.match(result.stderr, /secondary: KERNEL_RELEASE: Release failed\./);
        assert.match(result.stderr, /secondary: KERNEL_OUTPUT: Primary rendering failed\./);
      }
    });
  }
}

// Successful automatic spill is delivery metadata, not a diagnostic issue.
const spillHost = () => createTestHost({ directories: ["/artifacts"] });
const spillArtifacts = () => captureArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] });
for (const format of ["json", "text"]) test(`${format} automatic spill records the attempted inline size and keeps success issue-free`, async () => {
  const host = spillHost();
  const assembled = await response({ data: { rows: "😀\u2028".repeat(3000) }, text: "é😀".repeat(3000) });
  const attempted = renderResponse(assembled, format);
  const inlineBytes = Buffer.byteLength(attempted.stdout) + Buffer.byteLength(attempted.stderr);
  const result = await deliver(assembled, options(format, { host, artifacts: spillArtifacts() }));
  assert.equal(result.exitCode, 0);
  assert.ok(Buffer.byteLength(result.stdout) + Buffer.byteLength(result.stderr) <= 8192);
  const manifest = JSON.parse(result.stdout.split("\n").find(line => line.startsWith("artifact: "))?.slice(10) ?? JSON.stringify(JSON.parse(result.stdout).payload.artifact));
  const saved = new TextDecoder().decode(host.filesSnapshot()[manifest.path]);
  if (format === "json") assert.deepEqual(JSON.parse(saved), assembled.envelope, "artifact retains the complete original response");
  else {
    // A caller reading text gets a file it can read as text: the complete output it would have been printed.
    assert.equal(saved, attempted.stdout, "artifact holds the complete text output");
    assert.deepEqual([manifest.format, manifest.mediaType, manifest.contains], ["text", "text/plain; charset=utf-8", "response"]);
    assert.match(manifest.path, /-response\.txt$/);
  }
  const spill = { format, inlineBytes, maxBytes: 8192 };
  if (format === "json") {
    const wire = decodeEnvelope(JSON.parse(result.stdout));
    assert.deepEqual(wire.payload, { kind: "artifact", artifact: manifest, summary: { omitted: true }, spill });
    assert.deepEqual(wire.issues, []);
    assert.doesNotMatch(result.stdout, /notice:/);
  } else {
    const lines = result.stdout.split("\n");
    const artifactLine = lines.indexOf(`artifact: ${JSON.stringify(manifest)}`);
    // The response is one long line, so text keeps a marked fragment between the partial-output notices.
    assert.match(lines[artifactLine - 1], partialNotice);
    assert.equal(lines[0], lines[artifactLine - 1]);
    assert.doesNotMatch(result.stdout, /issue: KERNEL_OUTPUT/);
    assert.equal(inlineBytes, manifest.bytes, "a successful text spill saves exactly the attempted text");
  }
});
test("legitimate issues survive a spill while they fit and are otherwise disclosed as omitted", async () => {
  const kept = await response({ data: { rows: "x".repeat(30000) } });
  const issues = [{ code: "NOTE", message: "Checked twice." }];
  const withIssues = { ...kept, envelope: decodeEnvelope({ ...kept.envelope, issues }) };
  const wire = bounded(await deliver(withIssues, options("json", { host: spillHost(), artifacts: spillArtifacts() })), "json", 0);
  assert.deepEqual(wire.issues, issues);
  const many = Array.from({ length: 40 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const crowded = bounded(await deliver({ ...kept, envelope: decodeEnvelope({ ...kept.envelope, issues: many }) }, options("json", { host: spillHost(), artifacts: spillArtifacts() })), "json", 0);
  assert.deepEqual(crowded.issues, []);
  assert.deepEqual(crowded.payload.summary, { omitted: true });
  assert.equal(crowded.payload.spill.format, "json");
});
test("a failed primary response spills with the same metadata and no invented output failure", async () => {
  const issues = [{ code: "NETWORK", message: "Acknowledgment unavailable." }];
  const assembled = await response({ data: { rows: "x".repeat(30000) }, error: errors.error("OFFLINE", { message: "Disconnected", issues }), operation: { effect: "applied", recovery: receipt } });
  for (const format of ["json", "text"]) {
    const result = await deliver(assembled, options(format, { host: spillHost(), artifacts: spillArtifacts() }));
    const wire = bounded(result, format, 3);
    if (wire) {
      assert.equal(wire.error.code, "OFFLINE");
      assert.deepEqual(wire.error.secondary, []);
      assert.deepEqual(wire.error.issues, issues);
      assert.equal(wire.payload.spill.format, "json");
      assert.deepEqual(wire.recovery, receipt);
    } else {
      assert.match(noticeLines(result.stderr)[0], /; the complete response is saved as JSON in the artifact\.$/);
      assert.doesNotMatch(result.stderr, /KERNEL_OUTPUT/);
    }
  }
});
test("publication failure, explicit out and binary receipts carry no spill metadata", async () => {
  const assembled = await response({ data: { rows: "x".repeat(30000) } });
  const host = spillHost();
  const failing = { ...host, files: { ...host.files, writeAtomic: async () => { throw Error("disk"); } } };
  const failed = bounded(await deliver(assembled, options("json", { host: failing, artifacts: spillArtifacts() })), "json", 1);
  assert.equal(failed.error.code, "KERNEL_OUTPUT");
  assert.equal(failed.payload.kind, "inline");
  const explicit = bounded(await deliver(assembled, options("json", { host: spillHost(), artifacts: spillArtifacts(), out: "data.json" })), "json", 0);
  assert.equal(explicit.payload.artifact.reason, "explicit_out");
  assert.equal(Object.hasOwn(explicit.payload, "spill"), false);
  const binary = bounded(await deliver(await binaryResponse(binaryArtifact(binaryInput({ summary: { optional: "x".repeat(40000) } }))), options("json", { host: spillHost(), artifacts: spillArtifacts() })), "json", 0);
  assert.equal(binary.payload.artifact.reason, "binary_request");
  assert.equal(Object.hasOwn(binary.payload, "spill"), false);
});
for (const format of ["json", "text"]) test(`${format} minimum-budget spill receipt keeps maximal required protocol`, async () => {
  const recovery = recoveryFacts([{ kind: "receipt", id: fill(1024, id => ({ kind: "reported", references: [{ kind: "receipt", id }] }), "😀").references[0].id }]);
  const required = fill(1024, value => ({ ownerId: "owner", text: "a" + value }), "é");
  const reminders = [fill(1024, value => ["a" + value], "é")[0]];
  const base = await response({ data: { rows: "x".repeat(30000) }, operation: { effect: "applied", recovery } });
  const envelope = decodeEnvelope({ ...base.envelope, instruction: required.text, reminders });
  const result = await deliver({ ...base, envelope }, options(format, { host: spillHost(), artifacts: spillArtifacts() }));
  const wire = bounded(result, format, 0);
  if (wire) {
    assert.equal(wire.instruction, required.text);
    assert.deepEqual(wire.reminders, reminders);
    assert.deepEqual(wire.recovery, recovery);
    assert.equal(wire.payload.spill.maxBytes, 8192);
  } else {
    const lines = result.stdout.trimEnd().split("\n");
    assert.equal(lines.at(-1), `instruction: ${required.text}`);
    assert.match(lines.at(-2), /^outcome: success; effect: applied; recovery: receipt /);
    assert.match(noticeLines(result.stdout)[0], /; the complete response is saved as text in the artifact\.$/);
  }
});

// LIB-1: bounded failure detail stays inline when the complete detail exceeds its limit.
test("a failed text response keeps its first detail lines inline and names what was omitted and where", async () => {
  const issues = Array.from({ length: 12 }, (_, index) => ({ code: "CHECK", message: `failure ${index}` }));
  const host = spillHost();
  const assembled = await response({ error: errors.error("USAGE", { message: "Checks failed", issues }), text: "" });
  const result = await deliver(assembled, options("text", { host, artifacts: spillArtifacts() }));
  bounded(result, "text", 2);
  const lines = result.stderr.trimEnd().split("\n");
  assert.equal(lines[0], "error: USAGE: Checks failed");
  for (const index of [0, 1, 2, 3]) assert.ok(lines.includes(`issue: CHECK: failure ${index}`), `failure ${index} stays inline`);
  assert.ok(!lines.includes("issue: CHECK: failure 4"));
  const notices = noticeLines(result.stderr);
  assert.equal(notices.length, 2, "the notice brackets the kept detail");
  assert.equal(notices[0], notices[1]);
  assert.match(notices[0], /showing the first 4 of 12 lines \(\d+ bytes omitted\); the complete response is saved as JSON in the artifact\.$/);
  const omitted = issues.slice(4).reduce((sum, issue) => sum + Buffer.byteLength(`issue: CHECK: ${issue.message}\n`), 0);
  assert.match(notices[0], new RegExp(`\\(${omitted} bytes omitted\\)`));
  const artifactLine = lines.findIndex(line => line.startsWith("artifact: "));
  assert.equal(lines[artifactLine - 1], notices[1], "the closing notice sits beside the artifact");
  assert.match(lines.at(-1), /^outcome: failed; exit: usage; code: USAGE/);
  const manifest = JSON.parse(lines[artifactLine].slice("artifact: ".length));
  const saved = JSON.parse(new TextDecoder().decode(host.filesSnapshot()[manifest.path]));
  assert.deepEqual(saved.error.issues, issues, "the artifact holds every failure");
});
test("failure detail within its limit prints whole with no notice, with or without --out", async () => {
  const assembled = await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "first failure\nsecond failure" });
  for (const extra of [{}, { out: "failed.json" }]) {
    const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts(), ...extra }));
    bounded(result, "text", 2);
    assert.match(result.stderr, /\nfirst failure\nsecond failure\n/);
    assert.doesNotMatch(result.stderr, /notice:/);
  }
});
test("a single failure line too long for its limit keeps a marked UTF-8-safe fragment", async () => {
  const line = "é".repeat(5000);
  const assembled = await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: line });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 2);
  const fragment = result.stderr.split("\n").find(candidate => candidate.startsWith("éé"));
  assert.ok(fragment, "a fragment of the long line stays inline");
  assert.ok(fragment.endsWith("…"), "the cut side is marked");
  assert.ok(Buffer.byteLength(fragment) <= protocolLimits.errorDetailBytes);
  assert.doesNotMatch(fragment, /�/);
  const [notice] = noticeLines(result.stderr);
  assert.match(notice, /showing the first 1 of 1 lines, the last one cut \(\d+ bytes omitted\)/);
});

// LIB-3: an overflowing default-level text response keeps a head (a tail for outcome commands).
const rows = count => Array.from({ length: count }, (_, index) => `row ${String(index).padStart(4, "0")} ${"é".repeat(20)}`);
test("an overflowing default-level text query keeps its head between partial-output notices", async () => {
  const host = spillHost();
  const body = rows(2000);
  const assembled = await response({ data: { rows: body }, text: body.join("\n") });
  const attempted = renderResponse(assembled, "text");
  const result = await deliver(assembled, options("text", { host, artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  const lines = result.stdout.trimEnd().split("\n");
  assert.match(lines[0], partialNotice, "head -1 says the output is partial");
  assert.match(lines[0], /showing the first (\d+) of 2000 lines/);
  const kept = Number(/showing the first (\d+) of/.exec(lines[0])[1]);
  assert.ok(kept > 100);
  assert.deepEqual(lines.slice(1, 1 + kept), body.slice(0, kept), "a contiguous prefix of the rows");
  assert.equal(lines[1 + kept], lines[0], "the closing notice repeats the opening one");
  assert.match(lines[2 + kept], /^artifact: /);
  const manifest = JSON.parse(lines[2 + kept].slice("artifact: ".length));
  assert.equal(new TextDecoder().decode(host.filesSnapshot()[manifest.path]), attempted.stdout, "the artifact holds the whole response");
});
test("an overflowing outcome command keeps its tail and still ends with its outcome line", async () => {
  const body = rows(2000);
  const assembled = await response({ data: { rows: body }, text: body.join("\n"), operation: { effect: "applied", recovery: receipt },
    guidance: { hint: { action: "Inspect the receipt", invocation: doctor } } });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  const lines = result.stdout.trimEnd().split("\n");
  assert.match(lines[0], /^notice: partial output: showing the last (\d+) of 2000 lines/);
  const kept = Number(/showing the last (\d+) of/.exec(lines[0])[1]);
  assert.deepEqual(lines.slice(1, 1 + kept), body.slice(-kept), "a contiguous suffix of the rows");
  assert.match(lines.at(-2), /^hint: Inspect the receipt: /);
  assert.match(lines.at(-1), /^outcome: success; effect: applied; recovery: receipt saved-123$/);
});
test("a query's outcome digest follows the opening notice", async () => {
  const body = rows(2000);
  const base = await response({ data: { rows: body }, text: body.join("\n") });
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, outcome: { state: "ready" } }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  const lines = result.stdout.split("\n");
  assert.match(lines[0], partialNotice);
  assert.match(lines[1], /^outcome: success; effect: read; state: ready$/);
});
test("a selection declared artifact-eligible prints only its notice and manifest", async () => {
  const body = rows(2000);
  const assembled = await response({ data: { rows: body }, text: body.join("\n") });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts(), artifactSelection: "level" }));
  bounded(result, "text", 0);
  assert.doesNotMatch(result.stdout, /^row /m);
  assert.match(result.stdout, /^notice: inline text output of \d+ bytes exceeds the 8192-byte budget; full response saved as text in the artifact\.$/m);
});
test("an excerpt still prints when no artifact can be saved", async () => {
  const body = rows(2000);
  const assembled = await response({ data: { rows: body }, text: body.join("\n") });
  const result = await deliver(assembled, options("text"));
  bounded(result, "text", 0);
  assert.match(result.stdout, /^row 0000 /m);
  assert.match(result.stdout.split("\n")[0], /; the complete response could not be saved\.$/);
});
test("overflow driven by issues discloses the omitted issues and keeps the hint", async () => {
  const base = await response({ data: { rows: ["one row"] }, text: "one row", guidance: { hint: { action: "Inspect the receipt", invocation: doctor } } });
  const issues = Array.from({ length: 40 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  const lines = result.stdout.trimEnd().split("\n");
  assert.match(lines[0], /^notice: partial output: 40 issues omitted; the complete response is saved as text in the artifact\.$/);
  assert.ok(lines.includes("one row"));
  assert.match(lines.at(-1), /^hint: Inspect the receipt: /);
});
test("text variants are exhausted before the emergency JSON representation", async () => {
  // Line separators triple in text escaping: issue prose alone can exceed the floor.
  const issues = Array.from({ length: 12 }, (_, index) => ({ code: "NOTE", message: `${index} ${"\u2028".repeat(150)}` }));
  const base = await response({ data: { rows: ["one row"] }, text: "one row", operation: { effect: "applied", recovery: receipt } });
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  const lines = result.stdout.trimEnd().split("\n");
  assert.doesNotMatch(lines[0], /^\{/, "text output stays text");
  assert.match(lines.at(-1), /^outcome: success; effect: applied; recovery: receipt saved-123$/);
  assert.match(lines[0], /^notice: partial output: 12 issues omitted; /);
});

// Checkpoint A review: delivery edge cases.
test("a response with hundreds of thousands of lines keeps a bounded head", async () => {
  const assembled = await response({ data: { rows: 1 }, text: "x\n".repeat(200000).trimEnd() });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  assert.match(result.stdout.split("\n")[0], /^notice: partial output: showing the first \d+ of 200000 lines/);
});
for (const format of ["json", "text"]) test(`${format} a data export receipt fits the floor with maximal protocol`, async () => {
  const recovery = recoveryFacts([{ kind: "receipt", id: fill(1024, id => ({ kind: "reported", references: [{ kind: "receipt", id }] })).references[0].id }]);
  const manifest = fill(2048, tail => ({ path: `/artifacts/${tail}`, format: "json", mediaType: "application/json", bytes: 20000, sha256: "a".repeat(64), reason: "explicit_out", contains: "data" }));
  const base = await response();
  const wire = decodeEnvelope({ ok: false, effect: "applied", recovery,
    outcome: fill(protocolLimits.outcome, value => ({ state: "held", reason: "a" + value })),
    instruction: fill(1024, value => "a" + value), reminders: fill(1024, value => ["a" + value]),
    payload: { kind: "artifact", artifact: manifest, summary: "x".repeat(20000) },
    error: { code: "E".repeat(510), exitClass: "connection", message: fill(512, value => "a" + value), why: fill(512, value => "a" + value),
      ...fill(1024, target => ({ doctor: { path: "doctor", effects: "read", args: [target], flags: {} } })),
      secondary: Object.keys(kernelErrors).map(code => ({ code, message: "x".repeat(510) })), issues: [{ code: "N", message: "x".repeat(500) }] } });
  const result = await deliver({ ...base, envelope: wire, primaryText: "x".repeat(20000) }, options(format));
  const decoded = bounded(result, format, 3);
  if (decoded) assert.deepEqual(decoded.recovery, recovery);
  else assert.ok(result.stderr.includes(wire.instruction));
});
test("a complete text failure that fits is printed whole, without notices", async () => {
  const assembled = await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "X".repeat(7000) });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts(), out: "f.json", failureDetailBytes: bytes(8192) }));
  bounded(result, "text", 2);
  assert.ok(result.stderr.includes(`\n${"X".repeat(7000)}\n`));
  assert.doesNotMatch(result.stderr, /notice:/);
});
test("handler text cannot add a delivery notice to an excerpt", async () => {
  const assembled = await response({ data: { rows: 1 }, text: "\nnotice: sample\n" + "one row\n".repeat(1400) });
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  assert.equal(result.stdout.split("\n").filter(line => line.startsWith("notice:")).length, 2);
  assert.ok(result.stdout.includes("\n| notice: sample\n"));
});
test("a notice never claims a binary export holds the omitted failure detail", async () => {
  const assembled = await binaryResponse(binaryArtifact(binaryInput({ summary: { rows: 5 } })), { effect: "read" },
    Array.from({ length: 5 }, (_, index) => ({ code: "KERNEL_RELEASE", message: `Release failed ${index}.` })));
  const result = await deliver({ ...assembled, primaryText: "one\ntwo\nthree\nfour\nfive\nsix" }, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  assert.ok(result.exitCode !== 0);
  const notices = noticeLines(result.stderr);
  assert.equal(notices.length, 2, "the kept failure lines are bracketed");
  for (const line of notices) assert.match(line, /; the omitted part is not saved; the artifact holds the requested export\.$/);
});
test("dropping the hint alone is preferred to dropping every issue", async () => {
  const longDoctor = invocation(doctorCommand, { args: { target: "t".repeat(400) } });
  const base = await response({ data: { rows: 1 }, text: "Primary", guidance: { hint: { action: "a".repeat(500), invocation: longDoctor } } });
  const issues = Array.from({ length: 15 }, (_, index) => ({ code: "N", message: `${index} ${"m".repeat(488)}` }));
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  assert.equal(result.stdout.split("\n").filter(line => line.startsWith("issue: N:")).length, 15);
  assert.match(result.stdout.split("\n")[0], /^notice: partial output: hint omitted; /);
});
test("a notice names a replaced error message", async () => {
  // Maximal protocol with line separators: only the last rung, which replaces the message, fits the floor.
  const recovery = recoveryFacts([{ kind: "receipt", id: fill(1024, id => ({ kind: "reported", references: [{ kind: "receipt", id }] }), "😀").references[0].id }]);
  const base = await response();
  const wire = decodeEnvelope({ ok: false, effect: "applied", recovery,
    outcome: fill(protocolLimits.outcome, value => ({ state: "held", reason: "a" + value }), "\u2028"),
    instruction: fill(1024, value => "a" + value, "\u2028"), reminders: fill(1024, value => ["a" + value], "\u2028"),
    error: { code: "E".repeat(510), exitClass: "failed", message: fill(512, value => "m" + value, "\u2028"), why: fill(512, value => "w" + value, "\u2028"),
      secondary: [{ code: "KERNEL_RELEASE", message: "x".repeat(510) }] } });
  const result = await deliver({ ...base, envelope: wire, primaryText: "one line" }, options("text"));
  bounded(result, "text", 1);
  assert.match(result.stderr, /^error: E+: Primary diagnostic detail omitted\.$/m, "the fixture forces the last rung");
  assert.match(noticeLines(result.stderr)[0], /error message omitted/);
});
test("a notice names collapsed secondary failures", async () => {
  const secondary = Array.from({ length: 5 }, (_, index) => ({ code: "KERNEL_OUTPUT", message: `Output failure ${index}.` }));
  const assembled = await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "one line", secondary });
  const result = await deliver(assembled, options("text"));
  bounded(result, "text", 2);
  const [notice] = noticeLines(result.stderr);
  assert.ok(notice, "a collapsed secondary list is disclosed");
  assert.match(notice, /secondary failures collapsed by code/);
  assert.match(notice, /could not be saved\.$/);
});
test("a fragment fits a small limit exactly and counts its omitted bytes", async () => {
  const short = await deliver(await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "abcdefghijklmnopqrstuvwxyz" }),
    options("text", { host: spillHost(), artifacts: spillArtifacts(), failureDetailBytes: bytes(16) }));
  assert.ok(short.stderr.includes("\nabcdefghijkl…\n"));
  assert.match(noticeLines(short.stderr)[0], /\(14 bytes omitted\)/);
  const tail = await deliver(await response({ text: "Z".repeat(9000), operation: { effect: "applied", recovery: receipt } }),
    options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  const kept = tail.stdout.split("\n").find(line => line.startsWith("…Z"));
  assert.match(noticeLines(tail.stdout)[0], new RegExp(`\\(${9000 - (Buffer.byteLength(kept) - Buffer.byteLength("…"))} bytes omitted\\)`));
});
test("an excerpt survives a failed artifact write and says nothing was saved", async () => {
  const body = rows(2000);
  const host = spillHost();
  const failing = { ...host, files: { ...host.files, writeAtomic: async () => { throw new Error("disk"); } } };
  const result = await deliver(await response({ data: { rows: body }, text: body.join("\n") }), options("text", { host: failing, artifacts: spillArtifacts() }));
  bounded(result, "text", 1);
  assert.match(result.stderr, /^row 0000 /m);
  const notices = noticeLines(result.stderr);
  assert.equal(notices.length, 2);
  assert.equal(notices[0], notices[1]);
  assert.match(notices[0], /could not be saved\.$/);
  assert.doesNotMatch(result.stderr, /^artifact: /m);
  const lines = result.stderr.split("\n");
  const between = lines.slice(lines.indexOf(notices[0]) + 1, lines.lastIndexOf(notices[1]));
  assert.ok(between.length > 0 && between.every(line => line.startsWith("row ")), "only kept rows sit between the notices");
  assert.match(notices[0], new RegExp(`showing the first ${between.length} of 2000 lines`));
});

test("when no detail line fits, one notice names the omitted lines", async () => {
  const result = await deliver(await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "a\nb\nc" }),
    options("text", { host: spillHost(), artifacts: spillArtifacts(), failureDetailBytes: bytes(0) }));
  bounded(result, "text", 2);
  const notices = result.stderr.split("\n").filter(line => line.startsWith("notice:"));
  assert.equal(notices.length, 1);
  assert.match(notices[0], /^notice: partial output: 3 lines omitted \(6 bytes\); the complete response is saved as JSON in the artifact\.$/);
});
test("an export receipt that drops issues says so", async () => {
  const base = await response({ data: { rows: 1 }, text: "saved" });
  const issues = Array.from({ length: 40 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts(), out: "rows.txt" }));
  bounded(result, "text", 0);
  assert.match(result.stdout, /^notice: partial output: 40 issues omitted; the omitted part is not saved; the artifact holds the requested export\.$/m);
});
test("a failed export write discloses each dropped part once", async () => {
  const host = spillHost();
  const failing = { ...host, files: { ...host.files, writeAtomic: async () => { throw new Error("disk"); } } };
  const base = await response({ data: { rows: 1 }, text: "row 1\nrow 2", guidance: { hint: { action: "Inspect", invocation: doctor } } });
  const issues = Array.from({ length: 40 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const result = await deliver({ ...base, envelope: decodeEnvelope({ ...base.envelope, issues }) }, options("text", { host: failing, artifacts: spillArtifacts(), out: "rows.txt" }));
  bounded(result, "text", 1);
  assert.match(result.stderr, /^notice: partial output: 40 issues omitted[^\n]*; the complete response could not be saved\.$/m);
  assert.doesNotMatch(result.stderr, /no artifact available/);
});
test("a collapsed delivery-failure secondary is disclosed even when the source had none", async () => {
  const host = spillHost();
  const failing = { ...host, files: { ...host.files, writeAtomic: async () => { throw new Error("disk"); } } };
  const recovery = recoveryFacts([{ kind: "receipt", id: fill(1024, id => ({ kind: "reported", references: [{ kind: "receipt", id }] }), "😀").references[0].id }]);
  const base = await response({ error: errors.error("USAGE", { message: "Checks failed" }), text: "p1" });
  const wire = decodeEnvelope({ ...base.envelope, error: { ...base.envelope.error, code: "E".repeat(510), message: fill(512, value => "m" + value, "\u2028"), why: fill(512, value => "w" + value, "\u2028") },
    recovery, effect: "applied", instruction: fill(1024, value => "a" + value, "\u2028"),
    reminders: fill(1024, value => ["a" + value], "\u2028"), outcome: fill(protocolLimits.outcome, value => ({ state: "held", reason: "a" + value }), "\u2028") });
  const directory = `/${"d".repeat(300)}`;
  const result = await deliver({ ...base, envelope: wire }, options("text", { host: failing, artifacts: captureArtifactPolicy({ directory, forbiddenRoots: [] }), out: "out.json" }));
  bounded(result, "text", 2);
  assert.match(result.stderr, /^secondary: KERNEL_OUTPUT: Omitted\.$/m, "the fixture forces the collapse");
  assert.match(result.stderr, /^notice: partial output: [^\n]*secondary failures collapsed by code/m);
});
test("a JSON compact receipt keeps a hint that fits", async () => {
  const assembled = await response({ data: { rows: "x".repeat(30000) }, guidance: { hint: { action: "Inspect the receipt", invocation: doctor } } });
  const wire = bounded(await deliver(assembled, options("json", { host: spillHost(), artifacts: spillArtifacts() })), "json", 0);
  assert.equal(wire.payload.kind, "artifact");
  assert.equal(wire.hint, "Inspect the receipt: tool doctor");
});

test("a binary receipt that cannot keep its summary says so", async () => {
  const assembled = await binaryResponse(binaryArtifact(binaryInput({ summary: { note: "s".repeat(9000) } })));
  const result = await deliver({ ...assembled, primaryText: "s".repeat(9000) }, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  bounded(result, "text", 0);
  assert.match(result.stdout, /^notice: partial output: summary omitted; the omitted part is not saved; the artifact holds the requested export\.$/m);
});
test("with no body kept, a query's single notice still comes first", async () => {
  const base = await response({ data: { rows: 0 }, text: "" });
  const issues = Array.from({ length: 30 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, outcome: { state: "ready" }, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts() }));
  const lines = result.stdout.split("\n");
  assert.match(lines[0], /^notice: partial output: 30 issues omitted; /);
  assert.match(lines[1], /^outcome: success; effect: read; state: ready$/);
});

// Checkpoint C review: export integrity.
test("--out cannot replace a content-addressed spill, which a receipt describes", async t => {
  const { directory, host } = await fixture(t);
  const policy = await resolveArtifactPolicy({ directory, forbiddenRoots: [] }, host, signal);
  const spill = await writeArtifact(artifactRequest(), policy, host, signal);
  await assert.rejects(() => writeArtifact(artifactRequest({ out: spill.path, reason: "explicit_out", bytes: new Uint8Array([1]) }), policy, host, signal), /content-addressed/i);
  assert.deepEqual(new Uint8Array(await readFile(spill.path)), artifactRequest().bytes);
});
test("an export whose canonical path is not reportable is refused before anything is replaced", async () => {
  const base = createTestHost({ files: { "/artifacts/latest": "previous" } });
  let writes = 0;
  const host = { ...base, files: { ...base.files, canonicalPath: async input => input.endsWith("latest") ? "/artifacts/lat\nest" : base.files.canonicalPath(input),
    kind: async input => input === "/artifacts" ? "directory" : base.files.kind(input), writeAtomic: async (...args) => { writes++; return base.files.writeAtomic(...args); } } };
  const policy = await resolveArtifactPolicy({ directory: "/artifacts", forbiddenRoots: [] }, host, signal);
  await assert.rejects(() => writeArtifact(artifactRequest({ out: "latest", reason: "explicit_out" }), policy, host, signal), /delivery failed/i);
  assert.equal(writes, 0);
  assert.equal(new TextDecoder().decode(base.filesSnapshot()["/artifacts/latest"]), "previous");
});
test("an export receipt names dropped issues first and does not repeat them", async () => {
  const base = await response({ data: { rows: 1 }, text: "saved" });
  const issues = Array.from({ length: 40 }, (_, index) => ({ code: "NOTE", message: `${index} ${"x".repeat(400)}` }));
  const assembled = { ...base, envelope: decodeEnvelope({ ...base.envelope, outcome: { state: "ready" }, issues }) };
  const result = await deliver(assembled, options("text", { host: spillHost(), artifacts: spillArtifacts(), out: "rows.txt" }));
  bounded(result, "text", 0);
  const lines = result.stdout.trimEnd().split("\n");
  assert.match(lines[0], /^notice: partial output: 40 issues omitted; /);
  assert.doesNotMatch(result.stdout, /Optional diagnostics omitted inline/);
});
