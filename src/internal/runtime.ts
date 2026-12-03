import { recordTestEvent } from "./test-observation.js";
import type { Cli, RunRequest, RunResult, PostOperationContext, ArtifactPolicySource, SpillEvent } from "../runtime/index.js";
import type { Bytes } from "../values.js";
import { nodeHost } from "../runtime/index.js";
import type { Issue, KernelCode, SecondaryFailure } from "../results.js";
import { checkedError, kernelErrors } from "../results.js";
import type { EvaluatedGuidance } from "../guidance/index.js";
import { hint } from "../guidance/index.js";
import { cliConfiguration, cliRegistry, resolve, rebindInvocation } from "./registry.js";
import { execute, offlineExecution, usageExecution, withExecutionResult } from "./execution.js";
import type { ExecutionResult, PostOperationFacts } from "./execution.js";
import { checkEvaluatedGuidance } from "./guidance-rules.js";
import { frozenJson } from "./validation.js";
import { renderOffline } from "./help.js";
import { validationWriteHint } from "./invocations.js";
import { arbitrate, assembleResponse } from "./response.js";
import { captureArtifactPolicy, deliver, validateOutputBudget } from "./artifacts.js";
import type { CapturedArtifactPolicy } from "./artifacts.js";

const diagnostic = (code: KernelCode): Issue => ({ code, message: kernelErrors[code].description });

/** Collect independent sources while the execution owner still holds the app. */
async function collect<Contexts>(registry: object, input: PostOperationContext<Contexts>, source: ArtifactPolicySource<Contexts>,
  load?: () => Promise<{ readonly default: import("../runtime/index.js").GuidanceProvider<Contexts> }>,
): Promise<PostOperationFacts> {
  let guidance: EvaluatedGuidance | undefined;
  const issues: Issue[] = [];
  if (load) {
    let provided: unknown;
    let returned = false;
    try { provided = await (await load()).default(input); returned = true; }
    catch { issues.push(diagnostic(input.signal.aborted ? "KERNEL_CANCELLED" : "KERNEL_GUIDANCE")); }
    if (returned) {
      try {
        const checked = checkEvaluatedGuidance(provided);
        if (checked.commandPath !== input.command.spec.path) throw new TypeError("Wrong guidance command.");
        const candidates = checked.candidates.filter(candidate => {
          if (candidate.tier !== "hint") return true;
          try { rebindInvocation(registry, candidate.value.invocation); return true; }
          catch { issues.push(diagnostic("KERNEL_CONTRACT")); return false; }
        });
        const ids = new Set(candidates.map(candidate => candidate.provenance.ruleId));
        for (const event of checked.firings) recordTestEvent(input.signal, event);
        guidance = frozenJson({ ...checked, candidates, firings: checked.firings.filter(event => ids.has(event.ruleId)) }) as EvaluatedGuidance;
      } catch { issues.push(diagnostic("KERNEL_CONTRACT")); }
    }
  }
  // Capture only: filesystem preparation waits for delivery, after release. A
  // deferred failure matters only if delivery later needs an artifact.
  let artifacts: CapturedArtifactPolicy;
  try { artifacts = captureArtifactPolicy("resolve" in source ? await source.resolve(input) : source); }
  catch {
    artifacts = { ok: false, failure: { code: input.signal.aborted ? "KERNEL_CANCELLED" : "KERNEL_OUTPUT", message: "Artifact policy could not be collected." } };
  }
  return { issues, ...(guidance ? { guidance } : {}), artifacts };
}

/** The public production caller: owners retain parsing, lifetime, arbitration and bounds.
 * A selected format changes only the final representation, never parsing or execution. */
export async function runProduction<Contexts>(cli: Cli<Contexts>, request: RunRequest,
  selection: { readonly format?: "text" | "json" } = {}): Promise<RunResult> {
  const options = cliConfiguration(cli);
  const registry = cliRegistry(cli);
  // A selected format (runForTest) counts as the caller's --json for --out acceptance.
  const resolution = resolve(registry, request.argv, selection.format === undefined ? {} : { json: selection.format === "json" });
  const json = selection.format !== undefined ? selection.format === "json"
    : resolution.kind === "leaf" ? resolution.invocation.json : resolution.json;
  let budget;
  let execution: ExecutionResult;
  let facts: PostOperationFacts | undefined;
  let secondary: readonly SecondaryFailure[] = [];
  let invalidBudget = false;
  try { budget = validateOutputBudget(options.output.maxBytes); }
  catch { budget = validateOutputBudget(); invalidBudget = true; }
  // Offline projection runs before loading execution dependencies or acquiring a host.
  const offline = !invalidBudget && resolution.kind === "offline"
    ? await renderOffline(cli, { ...resolution, json: false }, request) : undefined;
  if (resolution.kind === "leaf") recordTestEvent(request.signal, { type: "command.resolve", commandPath: resolution.invocation.path,
    ...(resolution.invocation.input.level !== undefined ? { level: resolution.invocation.input.level } : {}) });
  const host = request.host ?? await nodeHost();
  if (invalidBudget) execution = usageExecution([{ code: "KERNEL_USAGE", message: "Output budget must be a safe integer of at least 8192 bytes." }]);
  else if (resolution.kind === "invalid") execution = usageExecution(resolution.issues);
  else if (offline) execution = offlineExecution(offline.data, () => offline.stdout);
  else if (resolution.kind === "leaf") {
    const completed = await execute(resolution.invocation, { ...request, host }, options.contexts,
      input => collect(registry, input, options.output.artifacts, options.guidance?.load));
    execution = completed.execution;
    facts = completed.facts;
    secondary = completed.secondary;
  } else throw new TypeError("Unresolved offline route.");
  // References are shaped by their original owner but must be runnable in this CLI.
  // Remove an invalid optional reference without erasing domain/effect facts.
  const referenceFailures: SecondaryFailure[] = [];
  let result = execution.result;
  if (result.hint) {
    try { result = { ...result, hint: hint(rebindInvocation(registry, result.hint.invocation), result.hint.action) }; }
    catch {
      const { hint: _invalid, ...retained } = result;
      result = retained;
      referenceFailures.push({ code: "KERNEL_CONTRACT", message: "Handler hint references an invalid invocation." });
    }
  }
  if (!result.ok && result.error.continuation) {
    try { rebindInvocation(registry, result.error.continuation); }
    catch {
      const { continuation: _invalid, ...retained } = result.error;
      result = { ...result, error: checkedError(retained, options.family.errors) };
      referenceFailures.push({ code: "KERNEL_CONTRACT", message: "Continuation references an invalid invocation." });
    }
  }
  execution = withExecutionResult(execution, result);
  // A successful check may suggest its write; explicit handler and rule hints win.
  const fallbackHint = resolution.kind === "leaf" && resolution.invocation.validation && result.ok
    ? validationWriteHint(registry, resolution.invocation) : undefined;
  recordTestEvent(request.signal, { type: "guidance.arbitrate" });
  const guidance = await arbitrate({ commandPath: resolution.kind === "leaf" ? resolution.invocation.command.spec.path : "",
    handler: result.instruction ? { instruction: result.instruction } : result.hint ? { hint: result.hint } : {},
    ...(facts?.guidance ? { evaluated: facts.guidance } : {}), ...(fallbackHint ? { fallbackHint } : {}), conflictSink: async event => {
      recordTestEvent(request.signal, event);
      await options.guidance?.conflictSink(event);
    } });
  const assembled = await assembleResponse(execution, { guidance, doctor: options.doctor, executable: options.name,
    secondary: [...secondary, ...referenceFailures, ...(facts?.issues ?? []).map(issue => {
      if (!Object.hasOwn(kernelErrors, issue.code)) throw new TypeError("Unknown hook failure code.");
      return { code: issue.code as KernelCode, message: issue.message };
    })] });
  // Routes that never reached the post-operation hook may use only a static policy;
  // an application-dependent resolver runs solely while its app is alive.
  const source = options.output.artifacts;
  const artifacts = facts?.artifacts ?? ("resolve" in source ? undefined : captureArtifactPolicy(source));
  const leaf = resolution.kind === "leaf" ? resolution.invocation : undefined;
  const spec = leaf?.command.spec;
  const level = leaf?.input.level;
  const output = level === undefined ? spec?.output : spec?.levels?.[level]?.output;
  return deliver(assembled, { format: json ? "json" : "text", budget, host, signal: request.signal,
    ...(artifacts ? { artifacts } : {}),
    ...(leaf?.input.out !== undefined ? { out: leaf.input.out } : {}),
    ...(!leaf?.validation && output === "artifact-eligible" ? { artifactSelection: level === undefined ? "default" : "level" } : {}),
    ...(spec?.failureDetail ? { failureDetailBytes: spec.failureDetail.maxBytes } : {}),
    // Only a command or twin that ran has a path to report; help and parse refusals do not.
    ...(leaf ? { onSpill: async (spill: { readonly format: "text" | "json"; readonly inlineBytes: Bytes; readonly maxBytes: Bytes }) => {
      const event: SpillEvent = frozenJson({ type: "output.spill", commandPath: leaf.path, ...(level !== undefined ? { level } : {}), ...spill });
      recordTestEvent(request.signal, event);
      try { await options.output.spillSink?.(event); } catch { /* The application's record of a spill never changes the response. */ }
    } } : {}) });
}
