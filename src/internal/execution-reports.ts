import type { AnyResult, ErrorCatalog, ErrorDefinitions, OperationEffect, ReportedRecovery } from "../results.js";
import { checkedError, checkOutcome, kernelError, recoveryFacts } from "../results.js";
import { hint, instruction } from "../guidance/index.js";
import type { HandlerGuidance } from "../guidance/index.js";
import type { AnyBinaryArtifactRequest } from "../disclosure.js";
import { checkBinaryRequest } from "./binary.js";
import type { JsonValue, NonEmpty } from "../values.js";
import { executableRecord } from "./runner-modules.js";
import { assertFields, assertRecord, frozenJson } from "./validation.js";

export function checkedResult(value: unknown, errors: ErrorCatalog<ErrorDefinitions>, binary: boolean): AnyResult {
  const raw = executableRecord(value);
  let binaryRequest: AnyBinaryArtifactRequest | undefined;
  if (Object.hasOwn(raw, "binary")) {
    if (!binary) throw new TypeError("Undeclared binary output.");
    const request = raw["binary"];
    checkBinaryRequest(request);
    binaryRequest = request;
    delete raw["binary"];
  }
  const result = frozenJson(raw); assertRecord(result);
  if (result["ok"] === true) {
    assertFields(result, ["ok", ...(binaryRequest ? [] : ["data"])], ["issues", "hint", "instruction", "outcome"]);
    if (Object.hasOwn(result, "issues")) kernelError("KERNEL_CONTRACT", { message: "Validate diagnostics.", issues: result["issues"] as readonly import("../results.js").Issue[] });
  } else if (result["ok"] === false && !binaryRequest) {
    assertFields(result, ["ok", "error"], ["data", "hint", "instruction", "outcome"]);
  } else throw new TypeError("Invalid result discriminant.");
  if (Object.hasOwn(result, "outcome")) checkOutcome(result["outcome"]);
  const guidance = checkedGuidance(result);
  const checked = { ...result, ...guidance, ...(binaryRequest ? { binary: binaryRequest } : {}),
    ...(result["ok"] === false ? { error: checkedError(result["error"], errors) } : {}) };
  // Exact result/effect and JSON checks above establish the erased report boundary.
  return Object.freeze(checked) as AnyResult;
}
/** Handler guidance is one optional tier, rebuilt through its bounded constructor. */
function checkedGuidance(record: Readonly<Record<string, unknown>>): HandlerGuidance {
  if (Object.hasOwn(record, "hint") && Object.hasOwn(record, "instruction")) throw new TypeError("Conflicting handler guidance.");
  if (Object.hasOwn(record, "hint")) {
    const value = record["hint"]; assertRecord(value); assertFields(value, ["invocation", "action"]);
    return { hint: hint(value["invocation"] as import("../commands.js").Invocation, value["action"] as string) };
  }
  if (Object.hasOwn(record, "instruction")) {
    const value = record["instruction"]; assertRecord(value); assertFields(value, ["ownerId", "text"]);
    return { instruction: instruction(value["ownerId"] as string, value["text"] as string) };
  }
  return {};
}
function reported(value: unknown): ReportedRecovery {
  const checked = frozenJson(value); assertRecord(checked); assertFields(checked, ["kind", "references"]);
  if (checked["kind"] !== "reported") throw new TypeError("Expected app-reported recovery.");
  return recoveryFacts(checked["references"] as NonEmpty<import("../results.js").RecoveryReference>);
}
/** Observe independently of result validation so malformed post-write data cannot erase facts. */
export function observeWrite(value: Readonly<Record<string, unknown>>, fallback: OperationEffect): OperationEffect {
  try {
    if (value["effect"] === "not_applied" && !Object.hasOwn(value, "recovery")) return Object.freeze({ effect: "not_applied" });
    if (value["effect"] === "applied") return Object.freeze({ effect: "applied", recovery: reported(value["recovery"]) });
    if (value["effect"] === "unknown") {
      // Applications report known IDs; unknown-acknowledgment provenance is runtime-owned.
      return Object.freeze({ effect: "unknown", recovery: reported(value["recovery"]) });
    }
  } catch { /* An invalid report cannot establish more certainty than the fallback. */ }
  return fallback;
}
export function checkedWrite(value: Readonly<Record<string, unknown>>, operation: OperationEffect, errors: ErrorCatalog<ErrorDefinitions>, binary: boolean): AnyResult {
  assertFields(value, ["effect", "result"], value["effect"] === "not_applied" ? [] : ["recovery"]);
  if (value["effect"] !== operation.effect || operation.effect === "read"
    || operation.effect !== "not_applied" && operation.recovery.kind !== "reported") {
    // observeWrite falls back when the reported recovery is refused; name that refusal.
    if (value["effect"] === "applied" || value["effect"] === "unknown") reported(value["recovery"]);
    throw new TypeError("Invalid write effect.");
  }
  const result = checkedResult(value["result"], errors, binary);
  if (result.ok && operation.effect !== "applied") throw new TypeError("Unapplied writes cannot succeed.");
  return result;
}

/** Preparation values may be opaque app objects; only the preview and guidance are
 * serialized. Refusals use normal checked error/guidance fields. */
export function checkedPreparation(value: unknown, errors: ErrorCatalog<ErrorDefinitions>): import("../results.js").Preparation<unknown> {
  const prepared = executableRecord(value);
  if (prepared["ok"] === true) {
    assertFields(prepared, ["ok", "value"], ["preview", "text", "hint", "instruction", "outcome"]);
    const { ok: _ok, value: opaque, ...visible } = prepared;
    const checked = frozenJson(visible);
    const text = checked["text"];
    if (text !== undefined && typeof text !== "string") throw new TypeError("Expected preparation text.");
    const outcome = checked["outcome"];
    if (outcome !== undefined) checkOutcome(outcome);
    return { ok: true, value: opaque, ...(text !== undefined ? { text } : {}), ...(Object.hasOwn(checked, "preview") ? { preview: checked["preview"] as JsonValue } : {}),
      ...(outcome !== undefined ? { outcome } : {}), ...checkedGuidance(checked) };
  }
  if (prepared["ok"] === false) {
    assertFields(prepared, ["ok", "error"], ["hint", "instruction", "outcome"]);
    const result = checkedResult(prepared, errors, false);
    if (result.ok) throw new TypeError("Expected a preparation refusal.");
    const outcome = result.outcome ? { outcome: result.outcome } : {};
    if (result.instruction) return { ok: false, error: result.error, ...outcome, instruction: result.instruction };
    return { ok: false, error: result.error, ...outcome, ...(result.hint ? { hint: result.hint } : {}) };
  }
  throw new TypeError("Invalid preparation result.");
}
