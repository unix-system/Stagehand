// Pushes a compact step list to the edit node and every client node of the session for the
// "Stagehand Progress" widget in each Studio window (`progress` command, docs/protocol.md).
// Fire-and-forget, coalesced to one send per interval.
import type { NodeRegistry } from "../broker/nodes.js";
import type { Run } from "./run.js";

export const PROGRESS_INTERVAL_MS = 150;
/** A paused run repeats its snapshot: a window that missed it would leave the user without a Continue button. */
export const PAUSED_INTERVAL_MS = 5_000;

export function pushProgress(run: Run, registry: NodeRegistry, intervalMs = PROGRESS_INTERVAL_MS): void {
  let ready = false;
  let sessionId: string | null = null;
  let timer: NodeJS.Timeout | null = null;

  const send = () => {
    timer = null;
    if (!ready) return;
    const targets = [registry.findEdit(), ...(sessionId ? registry.clients(sessionId) : [])].filter((n) => n != null);
    const now = Date.now();
    const steps = run.stepRecords().map((r) => ({
      id: r.id,
      display: r.title,
      target: r.target,
      ...(r.player !== undefined ? { player: r.player } : {}),
      status: r.status,
      verb: r.verb,
      soft: r.soft,
      timeoutMs: r.timeoutMs,
      ...(r.note !== undefined ? { note: r.note } : {}),
      ...(r.waitMs !== undefined ? { waitMs: r.waitMs, ...(r.label !== null ? { waitLabel: r.label } : {}) } : {}),
      ...(r.reason ? { reason: r.reason } : {}),
      // The widget counts on from elapsedMs with its own clock, so no clock sync is needed.
      ...(r.status === "running" && r.startedAt != null ? { elapsedMs: now - r.startedAt } : {}),
      ...(r.durationMs != null ? { durationMs: r.durationMs } : {}),
    }));
    const pause = run.paused();
    const snapshot = { runId: run.id, name: run.name, status: run.status, elapsedMs: run.elapsedMs(), total: run.totalSteps, finished: run.finishedSteps, steps, ...(pause ? { pause } : {}) };
    for (const n of targets) registry.send(n.nodeId, "progress", snapshot, { timeoutMs: 5_000 }).catch(() => {});
    if (pause) timer = setTimeout(send, PAUSED_INTERVAL_MS);
  };

  const off = run.on((ev) => {
    if (ev.type === "session.ready") {
      ready = true;
      sessionId = (ev.sessionId as string | null) ?? null;
    }
    if (ev.type === "run.finished") {
      if (timer) clearTimeout(timer);
      send();
      off();
      return;
    }
    if (!ready) return;
    if (ev.type === "run.paused" || ev.type === "run.resumed") {
      if (timer) clearTimeout(timer);
      timer = setTimeout(send, 0);
    } else if (!timer && (ev.type === "session.ready" || ev.type.startsWith("step."))) timer = setTimeout(send, intervalMs);
  });
}
