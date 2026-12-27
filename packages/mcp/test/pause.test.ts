import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { afterEach, describe, expect, it } from "vitest";
import type { Run } from "../src/engine/run.js";
import { createMcpServer } from "../src/server/index.js";
import { waitFor } from "./helpers/fakeNode.js";
import { type Harness, startHarness } from "./helpers/harness.js";

let h: Harness | null = null;
let client: Client | null = null;
afterEach(async () => {
  await client?.close();
  client = null;
  await h?.close();
  h = null;
});

const spec = (pause: Record<string, unknown>, extra: Record<string, unknown> = {}) => ({
  name: "try-it",
  session: { players: 1 },
  steps: [{ do: "character.jump", as: "p1" }, pause, { expect: "character.alive", as: "p1" }],
  ...extra,
});

async function paused(run: Run) {
  await waitFor(() => run.paused() !== null, 10_000);
  return run.paused()!;
}

/** The person presses a button in the widget of the test window. */
const press = (run: Run, action: string, note = "") =>
  h!.studio.client(1)!.events([{ type: "pause.response", runId: run.id, stepId: run.paused()!.stepId, action, note }]);

describe("pause steps", () => {
  it("wait for the button in Studio, show the pause there and keep the note", async () => {
    h = await startHarness();
    const run = h.daemon.runs.start({ input: spec({ pause: "Try the dash", save: "note" }) });
    expect(await paused(run)).toMatchObject({ stepId: "steps.1", message: "Try the dash", until: null, timeoutMs: 900_000 });
    await waitFor(() => h!.studio.clientProgress.some((p) => p.snapshot.pause?.message === "Try the dash"));
    await waitFor(() => h!.studio.progress.some((p) => p.pause?.stepId === "steps.1"));
    expect(h.studio.segments.at(-1)!.params.steps.map((s: any) => s.id)).toEqual(["steps.0"]); // nothing runs ahead
    await press(run, "continue", " feels good ");
    const r = await run.done;
    expect(r.status).toBe("passed");
    expect(r.steps[1]).toMatchObject({ status: "passed", value: { by: "user", note: "feels good" } });
    expect(h.studio.segments.find((s) => s.params.steps[0].id === "steps.2")!.params.vars.note).toBe("feels good");
    await waitFor(() => h!.studio.progress.at(-1)?.status === "passed");
    expect(h.studio.progress.at(-1).pause ?? null).toBeNull();
  });

  it("a reported problem fails the step with the note; stop cancels the run", async () => {
    h = await startHarness();
    const a = h.daemon.runs.start({ input: spec({ pause: "Look" }) });
    await paused(a);
    await press(a, "problem", "the door is stuck");
    const r = await a.done;
    expect(r.status).toBe("failed");
    expect(r.failure).toMatchObject({ step: "steps.1", reason: "the user reported a problem: the door is stuck" });
    const b = h.daemon.runs.start({ input: spec({ pause: "Look" }) });
    await paused(b);
    await press(b, "stop");
    expect((await b.done).status).toBe("cancelled");
  });

  it("does not count against the run's time budget", async () => {
    h = await startHarness();
    const run = h.daemon.runs.start({ input: spec({ pause: "Take your time" }, { timeout: "600ms" }) });
    await paused(run);
    await new Promise((r) => setTimeout(r, 900));
    expect(run.paused()).not.toBeNull();
    await press(run, "continue");
    expect((await run.done).status).toBe("passed");
  });

  it("timeout fails, or continues when the step says so", async () => {
    h = await startHarness();
    const r = await h.daemon.runs.start({ input: spec({ pause: "Look", timeout: "100ms" }) }).done;
    expect(r.failure).toMatchObject({ step: "steps.1", error: { code: "TIMEOUT" } });
    const ok = await h.daemon.runs.start({ input: spec({ pause: "Look", timeout: "100ms", onTimeout: "continue" }) }).done;
    expect(ok.status).toBe("passed");
    expect(ok.steps[1]!.value).toMatchObject({ by: "timeout" });
  });

  it("until: continues by itself once the condition holds, and stops watching when answered first", async () => {
    let near = false;
    h = await startHarness({ impl: (s) => (s.name === "character.near" ? { status: "passed", delayMs: near ? 0 : 60_000 } : { status: "passed" }) });
    const pause = { pause: "Walk to the flag", as: "p1", until: { wait: "character.near", to: [0, 5, 0] } };
    const a = h.daemon.runs.start({ input: spec(pause) });
    expect((await paused(a)).until).toMatch(/character\.near/);
    await waitFor(() => h!.studio.segments.some((s) => s.params.segmentId === "steps.1.until"));
    await press(a, "continue");
    const r = await a.done; // the condition is still being watched for 60 s: it must have been cancelled
    expect(r.status).toBe("passed");
    expect(r.steps[1]!.value).toMatchObject({ by: "user" });
    near = true;
    const b = await h.daemon.runs.start({ input: spec(pause) }).done;
    expect(b.status).toBe("passed");
    expect(b.steps[1]!.value).toMatchObject({ by: "condition" });
  });

  it("errors the game logs meanwhile are counted, not failures", async () => {
    h = await startHarness();
    const run = h.daemon.runs.start({ input: spec({ pause: "Break it" }) });
    await paused(run);
    await h.studio.serverLog("error", "Gun: attempt to index nil");
    await waitFor(() => run.events.some((e) => e.type === "log"));
    await press(run, "continue");
    const r = await run.done;
    expect(r.status).toBe("passed");
    expect(r.steps[1]!.value).toMatchObject({ errors: 1 });
  });

  it("an answer to another step is ignored, and skipPauses does not wait", async () => {
    h = await startHarness();
    const run = h.daemon.runs.start({ input: spec({ pause: "Look" }) });
    await paused(run);
    await h.studio.client(1)!.events([{ type: "pause.response", runId: run.id, stepId: "steps.9", action: "continue", note: "" }]);
    expect(run.paused()).not.toBeNull();
    await press(run, "continue");
    await run.done;
    const r = await h.daemon.runs.start({ input: spec({ pause: "Look" }), skipPauses: true }).done;
    expect(r.status).toBe("passed");
    expect(r.steps[1]).toMatchObject({ status: "skipped" });
  });
});

describe("pauses through the tools", () => {
  const textOf = (r: any): string => r.content.map((c: any) => c.text).join("\n");

  async function connect() {
    h = await startHarness();
    const server = createMcpServer(h.daemon);
    const [a, b] = InMemoryTransport.createLinkedPair();
    await server.connect(a);
    client = new Client({ name: "test", version: "1" });
    await client.connect(b);
    return client;
  }

  it("run_steps returns when the run pauses; resume_run answers; tail_run waits for the end", async () => {
    const c = await connect();
    const text = textOf(await c.callTool({ name: "run_steps", arguments: { steps: spec({ pause: "Try the dash" }).steps, session: { players: 1 } } }));
    expect(text).toMatch(/## Paused/);
    expect(text).toContain("Try the dash");
    expect(text).toMatch(/tail_run with until: "finished"/);
    const end = c.callTool({ name: "tail_run", arguments: { runId: h!.daemon.runs.active()!.id, until: "finished", afterSeq: h!.daemon.runs.active()!.summary().lastSeq } });
    await new Promise((r) => setTimeout(r, 50));
    const answered = JSON.parse(textOf(await c.callTool({ name: "resume_run", arguments: { note: "ok" } })));
    expect(answered.answered).toBe("steps.1");
    expect(textOf(await end)).toMatch(/run\.finished/);
    const again: any = await c.callTool({ name: "resume_run", arguments: {} });
    expect(again.isError).toBe(true);
  });

  it("pauses: skip runs through", async () => {
    const c = await connect();
    const text = textOf(await c.callTool({ name: "run_steps", arguments: { steps: spec({ pause: "Look" }).steps, session: { players: 1 }, pauses: "skip" } }));
    expect(text).toMatch(/passed/i);
    expect(text).not.toMatch(/## Paused/);
  });
});
