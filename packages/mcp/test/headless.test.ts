import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { luauString } from "../src/broker/studiomcp/mailbox.js";
import { Daemon, type DaemonOptions } from "../src/daemon.js";
import { FakeHeadless } from "./helpers/fakeHeadless.js";
import { waitFor } from "./helpers/fakeNode.js";

const open: Daemon[] = [];
afterEach(async () => {
  for (const d of open.splice(0)) await d.stop();
});

function daemon(studio: FakeHeadless | null, extra: Partial<DaemonOptions> = {}): Daemon {
  const d = new Daemon({
    root: fs.mkdtempSync(path.join(os.tmpdir(), "sh-headless-")),
    transport: "auto",
    lazy: true,
    port: 0,
    discoverMs: 50,
    channelSdk: { sdk: null, error: "none" },
    studioMcp: studio ? async () => studio : false,
    headlessBundle: () => "--bundle",
    settleMs: 20,
    log: () => {},
    ...extra,
  });
  open.push(d);
  return d;
}

const spec = (steps: unknown[], session: Record<string, unknown> = { players: 1 }) => ({ name: "t", session, steps });

describe("headless Studio", () => {
  it("runs a test through Studio's MCP server, then stops it and gives the Studio back", async () => {
    const s = new FakeHeadless();
    const d = daemon(s);
    await d.useStudio("demo");
    expect(d.registry.edits()).toMatchObject([{ placeName: "demo.rbxl", transport: "studiomcp" }]);
    const r = await d.runs.start({ input: spec([{ do: "character.jump", as: "p1" }, { pause: "Look" }, { expect: "character.alive", as: "p1" }]) }).done;
    expect(r.status, JSON.stringify(r.failure)).toBe("passed");
    expect(r.steps[1]).toMatchObject({ status: "skipped" }); // nobody is there to answer
    await d.sessions.end();
    await waitFor(() => s.mode === "Edit");
    expect(s.plays).toEqual([true, false]);
    expect([...s.nodes.keys()]).toEqual(["Edit"]);
    await d.stop();
    expect(s.nodes.size).toBe(0);
    expect(s.closed).toBe(true);
  });

  it("run mode is a Play test whose player is removed first; a start right after a stop is repeated", async () => {
    const s = new FakeHeadless();
    s.stopping = 1;
    const d = daemon(s);
    await d.useStudio("demo");
    const r = await d.runs.start({ input: spec([{ do: "session.wait", duration: "10ms" }], { mode: "run" }) }).done;
    expect(r.status, JSON.stringify(r.failure)).toBe("passed");
    expect(s.kicked).toBe(true);
    expect(s.nodes.has("Client")).toBe(false);
  });

  it("the next session waits while Studio still shows the last test, but not for someone else's", async () => {
    const s = new FakeHeadless();
    const d = daemon(s);
    await d.useStudio("demo");
    const run = (mode: string) => d.runs.start({ input: spec([{ do: "session.wait", duration: "10ms" }], { mode, reuse: false }) }).done;
    s.lagging = 0;
    expect((await run("run")).status).toBe("passed");
    await waitFor(() => s.mode === "Edit");
    s.lagging = 3;
    const r = await run("play");
    expect(r.status, JSON.stringify(r.failure)).toBe("passed");

    const other = new FakeHeadless();
    other.mode = "Play";
    const e = daemon(other);
    await e.useStudio("demo");
    const t0 = Date.now();
    const refused = await e.runs.start({ input: spec([{ do: "session.wait", duration: "10ms" }]) }).done;
    expect(JSON.stringify(refused.failure)).toMatch(/already in Play mode, started by something else/);
    expect(Date.now() - t0).toBeLessThan(3_000);
  });

  it("a lost answer neither drops nor repeats a command", async () => {
    const s = new FakeHeadless();
    const d = daemon(s);
    await d.useStudio("demo");
    const edit = d.registry.edits()[0]!;
    s.flaky = 1;
    await d.registry.send(edit.nodeId, "inspect", { path: "game" }, { timeoutMs: 5_000 });
    await d.registry.send(edit.nodeId, "inspect", { path: "game" }, { timeoutMs: 5_000 });
    expect(s.nodes.get("Edit")!.commands.filter((c) => c.type === "inspect")).toHaveLength(2);
  });

  it("multiplayer is refused with the reason", async () => {
    const d = daemon(new FakeHeadless());
    await d.useStudio("demo");
    const r = await d.runs.start({ input: spec([{ do: "character.jump", as: "p1" }], { players: 2 }) }).done;
    expect(r.status).toBe("error");
    expect(JSON.stringify(r)).toMatch(/headless Studio can only test with one player/);
  });

  it("a Studio of another project is not touched, only named", async () => {
    const s = new FakeHeadless();
    const d = daemon(s);
    await d.ensureStudio();
    expect(s.nodes.size).toBe(0);
    expect(d.headless!.others()).toHaveLength(1);
    await expect(d.useStudio("elsewhere")).rejects.toThrow(/no attached Studio matches place "elsewhere".*"demo\.rbxl" \(headless\)/);
  });

  it("the project's own place is used without being asked for", async () => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "sh-headless-"));
    fs.writeFileSync(path.join(root, "default.project.json"), JSON.stringify({ name: "demo" }));
    const d = daemon(new FakeHeadless(), { root });
    await d.ensureStudio();
    expect(d.registry.edits()).toHaveLength(1);
  });

  it("quotes any JSON for Luau", () => {
    expect(luauString("{}")).toBe("[[\n{}]]");
    expect(luauString('["a]]b"]')).toBe('[=[\n["a]]b"]]=]');
    expect(luauString("x]")).toBe("[=[\nx]]=]");
  });
});
