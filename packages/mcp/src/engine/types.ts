// Run-level types shared by the runner, reporter and MCP layer.
import type { Actor, ErrorObject, LogOrigin } from "../broker/protocol.js";
import type { Diagnostic } from "../spec/types.js";
import type { Phase } from "./plan.js";

export type RunStatus = "queued" | "running" | "passed" | "failed" | "cancelled" | "error";
export type StepRecordStatus = "pending" | "running" | "passed" | "failed" | "skipped" | "cancelled";

export interface RunEvent {
  seq: number;
  type: string;
  /** ms since run start */
  t: number;
  [k: string]: unknown;
}

export interface LogRecord {
  t: number;
  level: "info" | "warn" | "error";
  message: string;
  nodeId: string;
  role: string;
  stepId: string | null;
  /** Errors only. */
  origin?: LogOrigin;
  /**
   * The error does not fail steps or `log.noErrors`: it did not come from a script (and `failOnError` is not
   * "any"), or it matched the spec's `ignoreErrors`.
   */
  ignored?: boolean;
}

export interface StepRecord {
  id: string;
  phase: Phase;
  display: string;
  verb: string;
  name: string | null;
  label: string | null;
  actor: Actor | null;
  target: string;
  nodeId: string | null;
  soft: boolean;
  /** The label, or the step in plain English, for the person who watches ("Press E"). */
  title: string;
  /** Index of the player that the step is about; absent when it is about none. */
  player?: number;
  /** The section's `note`: what these steps test. */
  note?: string;
  /** `session.wait` only: how long it waits (0 = not known before the run). */
  waitMs?: number;
  /** Step budget (ms) as compiled; `expect` without `within` is instant (withinMs null). */
  timeoutMs: number;
  withinMs: number | null;
  status: StepRecordStatus;
  durationMs: number | null;
  startedAt: number | null;
  value?: unknown;
  reason?: string;
  expected?: unknown;
  actual?: unknown;
  error?: ErrorObject;
  /** One-line suggestion for the author, derived by the daemon from the failure shape. */
  hint?: string;
  skipReason?: string;
}

/** A `pause` step that is waiting right now. */
export interface PauseInfo {
  stepId: string;
  message: string;
  /** Player whose window the pause is meant for; null = every window. */
  actor: Actor | null;
  /** What ends the pause by itself, for display. */
  until: string | null;
  elapsedMs: number;
  timeoutMs: number;
}

export type PauseAction = "continue" | "problem" | "stop";

export interface FailureInfo {
  step: string | null;
  display: string | null;
  /** What the failed section tests. */
  note?: string;
  phase: Phase | null;
  reason: string;
  expected?: unknown;
  actual?: unknown;
  error?: ErrorObject;
  hint?: string;
  node: string | null;
  logsAround: LogRecord[];
}

export interface RunResult {
  runId: string;
  name: string;
  status: Exclude<RunStatus, "queued" | "running">;
  startedAt: string;
  finishedAt: string;
  durationMs: number;
  dir: string;
  session: { sessionId: string | null; mode: string; players: number; reused: boolean } | null;
  counts: Record<"passed" | "failed" | "skipped" | "cancelled" | "pending", number>;
  failure: FailureInfo | null;
  /** Soft failures (recorded, did not abort). */
  softFailures: string[];
  steps: StepRecord[];
  vars: Record<string, unknown>;
  errors: Diagnostic[];
  warnings: Diagnostic[];
  /** `ignored` is the part of `error` that could not fail the run. */
  logCounts: { info: number; warn: number; error: number; ignored?: number };
}

/** Snapshot of a run that is still going (same shape, live status, no finishedAt). */
export interface PartialRunResult extends Omit<RunResult, "status" | "finishedAt"> {
  status: RunStatus;
  finishedAt: string | null;
  paused?: PauseInfo | null;
}
