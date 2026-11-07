import { afterEach, describe, expect, it } from "vitest";
import { Daemon } from "../src/daemon.js";
import { frameMessage, FramingError, Reassembler, sha1Hex } from "../src/broker/native/framing.js";
import { FakeEdit, FakeStudio, until } from "./helpers/fakeChannel.js";
import os from "node:os";
import fs from "node:fs";
import path from "node:path";

const open: Daemon[] = [];
afterEach(async () => {
  for (const d of open.splice(0)) await d.stop().catch(() => {});
});

function daemon(studio: FakeStudio, extra: Partial<ConstructorParameters<typeof Daemon>[0]> = {}): Daemon {
  const d = new Daemon({
    root: fs.mkdtempSync(path.join(os.tmpdir(), "sh-native-")),
    transport: "native",
    channelSdk: { sdk: studio.sdk(), error: null },
    nativePollMs: 40,
    nativeGraceMs: 400,
    registry: { expiryMs: 200, sweepMs: 50 },
    log: () => {},
    ...extra,
  });
  open.push(d);
  return d;
}

async function linked(extra: Partial<ConstructorParameters<typeof Daemon>[0]> = {}) {
  const studio = new FakeStudio(100);
  const edit = new FakeEdit(studio);
  const d = daemon(studio, extra);
  await d.start();
  await until(() => d.nativeStatus()!.targets[0]?.link != null && edit.route === d.route);
  const nodeId = await edit.attachEdit();
  return { studio, edit, d, nodeId };
}

describe("native framing", () => {
  it("passes small messages through and chunks large ones with a verified hash", () => {
    expect(frameMessage('{"t":"x"}', "a")).toEqual(['{"t":"x"}']);
    const big = JSON.stringify({ t: "res", data: "λ\"\\".repeat(400_000) });
    const frames = frameMessage(big, "x1");
    expect(frames.length).toBeGreaterThan(3);
    for (const f of frames) expect(Buffer.byteLength(f)).toBeLessThan(1024 * 1024);
    const r = new Reassembler();
    let out: string | null = null;
    for (const f of frames) out = r.accept(JSON.parse(f));
    expect(out).toBe(big);
    expect(sha1Hex(out!)).toBe(sha1Hex(big));
  });

  it("rejects out-of-order, unknown and corrupted chunks", () => {
    const frames = frameMessage(JSON.stringify({ d: "y".repeat(600_000) }), "x2").map((f) => JSON.parse(f));
    expect(() => new Reassembler().accept(frames[1])).toThrow(FramingError);
    const r = new Reassembler();
    r.accept(frames[0]);
    expect(() => r.accept(frames[2])).toThrow(FramingError);
    const bad = new Reassembler();
    for (const f of frames) f.h = "0".repeat(40);
    for (let i = 0; i < frames.length - 1; i++) bad.accept(frames[i]);
    expect(() => bad.accept(frames[frames.length - 1])).toThrow(/hash/);
  });
});

describe("native bridge", () => {
  it("links to the Edit endpoint, attaches the edit node and pushes commands without polling", async () => {
    const { d, edit, nodeId } = await linked();
    expect(d.registry.get(nodeId)).toMatchObject({ role: "edit", transport: "native" });
    expect(await d.registry.send(nodeId, "ping", {}, { timeoutMs: 2000 })).toEqual({ pong: true });
    expect(edit.commands.at(-1)).toMatchObject({ node: nodeId, type: "ping" });
    expect(edit.commands.at(-1)!.id).toMatch(new RegExp(`^${d.route}\\.c_`));
  });

  it("keeps an idle native node past the HTTP poll expiry", async () => {
    const { d, nodeId } = await linked();
    await new Promise((r) => setTimeout(r, 600)); // expiryMs is 200
    expect(d.registry.has(nodeId)).toBe(true);
  });

  it("applies commit-acknowledged events once and never echoes a reply", async () => {
    const { d, edit, studio } = await linked();
    const seen: string[] = [];
    d.registry.on((e) => e.kind === "event" && seen.push(e.event.type));
    const before = studio.received.length;
    await edit.events([{ seq: 1, type: "node.ready", t: 0, catalogHash: "h" }]);
    await until(() => seen.includes("node.ready"));
    await new Promise((r) => setTimeout(r, 60));
    expect(studio.received.slice(before).filter((m) => m.msg.t === "res")).toHaveLength(0);
  });

  it("rejects results and events for nodes the channel does not own", async () => {
    const { edit } = await linked();
    const r = await edit.send({ method: "POST", path: "/events", body: { node: "n_999", events: [] } });
    expect(r!.status).toBe(410);
  });

  it("retries the exact bytes after a pipe drop before the receipt and delivers one action", async () => {
    const { d, edit, studio, nodeId } = await linked();
    studio.dropAfterNextSend = true;
    const p = d.registry.send(nodeId, "ping", {}, { timeoutMs: 5000 });
    expect(await p).toEqual({ pong: true });
    expect(edit.commands.filter((c) => c.type === "ping")).toHaveLength(1);
    await until(() => d.nativeStatus()!.targets[0]!.state === "linked");
  });

  it("re-reads from the old cursor after reconnect and applies each inbound message once", async () => {
    const { d, edit, studio, nodeId } = await linked();
    const types: number[] = [];
    d.registry.on((e) => e.kind === "event" && e.event.type === "mark" && types.push(Number(e.event.n)));
    await edit.events([{ seq: 1, type: "mark", t: 0, n: 1 }]);
    await until(() => types.length === 1);
    studio.dropPipes();
    await until(() => d.nativeStatus()!.targets[0]!.state === "lost");
    await edit.events([{ seq: 2, type: "mark", t: 0, n: 2 }]); // arrives while the daemon has no pipe
    await until(() => d.nativeStatus()!.targets[0]!.state === "linked");
    await until(() => types.length === 2);
    expect(types).toEqual([1, 2]);
    expect(d.registry.has(nodeId)).toBe(true);
  });

  it("rejects an in-flight command as interrupted when the pipe stays down past the grace period", async () => {
    const { d, edit, studio, nodeId } = await linked();
    edit.holdResults = true;
    const p = d.registry.send(nodeId, "ping", {}, { timeoutMs: 10_000 });
    p.catch(() => {});
    await until(() => edit.commands.some((c) => c.type === "ping"));
    studio.dead = true;
    studio.refuse = true;
    studio.dropPipes();
    await expect(p).rejects.toThrow(/interrupted, outcome unknown/);
    expect(d.registry.has(nodeId)).toBe(false);
  });

  it("closes the link and detaches nodes on a conflicting sequence", async () => {
    const { d, studio, nodeId } = await linked();
    const chan = [...studio.chans.values()][0]!;
    chan.down.push({ seq: 99, data: "{}" }); // the plugin side believes more was committed than we sent
    const p = d.registry.send(nodeId, "ping", {}, { timeoutMs: 2000 });
    await expect(p).rejects.toThrow(/channel failed/);
    expect(d.registry.has(nodeId)).toBe(false);
  });

  it("detaches stale nodes on a new plugin generation and links the new one", async () => {
    const { d, edit, studio, nodeId } = await linked();
    studio.reloadPlugin();
    await until(() => !d.registry.has(nodeId));
    await until(() => d.nativeStatus()!.targets[0]?.endpointGeneration === studio.endpoint && edit.route === d.route);
    expect(d.nativeStatus()!.targets[0]!.link!.closed).toBe(false);
    expect(studio.received.filter((m) => m.msg.t === "hello")).toHaveLength(2);
  });

  it("treats a Studio restart as lost work", async () => {
    const { d, studio, nodeId } = await linked();
    studio.restart();
    await until(() => !d.registry.has(nodeId), 4000);
  });

  it("chunks a result larger than one channel message and resolves the command once", async () => {
    const { d, edit, nodeId } = await linked();
    edit.handlers.eval = () => ({ value: "é".repeat(900_000) });
    const big = (await d.registry.send(nodeId, "eval", { code: "x" }, { timeoutMs: 5000 })) as { value: string };
    expect(big.value.length).toBe(900_000);
  });

  it("handles empty-string and non-JSON channel data without wedging the stream", async () => {
    const { d, studio, nodeId } = await linked();
    const h = [...studio.chans.keys()][0]!;
    studio.pluginSend(h, "");
    studio.pluginSend(h, "not json");
    expect(await d.registry.send(nodeId, "ping", {}, { timeoutMs: 2000 })).toEqual({ pong: true });
  });

  it("gives two daemons distinct channels and routes each command to its own owner", async () => {
    const studio = new FakeStudio(7);
    const a = daemon(studio);
    const b = daemon(studio);
    // the one plugin serves both sessions; its per-session state is a FakeEdit keyed by handle
    const sessions = new Map<string, FakeEdit>();
    studio.onDown = (handle, msg) => {
      let e = sessions.get(handle);
      if (!e) sessions.set(handle, (e = new FakeEdit(studio, false)));
      e.onDown(handle, msg);
    };
    await a.start();
    await b.start();
    await until(() => sessions.size === 2 && [...sessions.values()].every((e) => e.route));
    expect(new Set([...studio.chans.values()].map((c) => c.owner)).size).toBe(2);
    const editOf = (d: Daemon) => [...sessions.values()].find((e) => e.route === d.route)!;
    const ea = editOf(a);
    const eb = editOf(b);
    const na = await ea.attachEdit();
    const nb = await eb.attachEdit();
    await a.registry.send(na, "ping", {}, { timeoutMs: 2000 });
    expect(ea.commands.filter((c) => c.type === "ping")).toHaveLength(1);
    expect(eb.commands.filter((c) => c.type === "ping")).toHaveLength(0);
    await b.registry.send(nb, "ping", {}, { timeoutMs: 2000 });
    expect(eb.commands.filter((c) => c.type === "ping")).toHaveLength(1);
    expect(a.registry.list()).toHaveLength(1);
    expect(b.registry.list()).toHaveLength(1);
  });

  it("stays out of the way when the SDK is missing and reports why", async () => {
    const d = new Daemon({ root: os.tmpdir(), transport: "auto", channelSdk: { sdk: null, error: "no sdk here" }, log: () => {}, port: 0 });
    open.push(d);
    await d.start();
    expect(d.nativeStatus()).toMatchObject({ available: false, error: "no sdk here" });
  });
});
