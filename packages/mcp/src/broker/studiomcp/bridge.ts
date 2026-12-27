// Headless transport (docs/protocol.md "Headless transport"): drives one headless Studio through Studio's MCP
// server. The daemon injects a copy of the plugin's node into each DataModel and talks to it through a Mailbox.
// Starting and ending tests, which the plugin's Launcher does in a normal Studio, is done here: commands about
// that never reach a node.
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { ancestors } from "../native/sdk.js";
import { matchesPlace, type NodeRegistry, type NodeSink } from "../nodes.js";
import { type Command, type ErrorObject, StagehandError } from "../protocol.js";
import { handleNodeRequest } from "../rpc.js";
import type { DataModel, HeadlessStudio, StudioMcp } from "./client.js";
import { luauString, Mailbox } from "./mailbox.js";

export interface HeadlessBridgeOptions {
  registry: NodeRegistry;
  /** Names this daemon in the Studio it uses, so two daemons can share one. */
  route: string;
  connect: (onClose: () => void) => Promise<StudioMcp>;
  /** The packed plugin (scripts/plugin-bundle.mjs). */
  bundle: () => string;
  log?: (m: string) => void;
}

interface Test {
  sessionId: string;
  mode: string;
  players: number;
  startedAt: number;
}

interface Peer {
  on: DataModel;
  mailbox: Mailbox;
  nodeId: string | null;
}

export interface HeadlessStatus {
  error: string | null;
  /** Headless Studios seen by the last look. */
  studios: Array<{ name: string; placeId: number; mode: string; used: boolean }>;
}

const INJECT_TIMEOUT_MS = 30_000;
const ATTACH_TIMEOUT_MS = 5_000;
const STOPPING_WAIT_MS = 15_000;
const REMOVE_PLAYERS = `local players = game:GetService("Players")
local deadline = os.clock() + 10
repeat
	for _, p in players:GetPlayers() do p:Kick("this test runs without players") end
	task.wait(0.1)
until #players:GetPlayers() == 0 or os.clock() > deadline`;

export const placeNameOf = (s: HeadlessStudio): string => s.file ?? s.name;

/** dist/headless.luau: next to the bundle, or in dist when running from source. */
export function readBundle(): string {
  const here = path.dirname(fileURLToPath(import.meta.url));
  const file = ancestors(here).slice(0, 5).flatMap((d) => [path.join(d, "headless.luau"), path.join(d, "dist/headless.luau")]).find((f) => existsSync(f));
  if (!file) throw new Error("the headless plugin bundle is missing; rebuild stagehand-mcp (pnpm --filter stagehand-mcp build)");
  return readFileSync(file, "utf8");
}

export class HeadlessBridge {
  private mcp: Promise<StudioMcp> | null = null;
  private studio: HeadlessStudio | null = null;
  private seen: HeadlessStudio[] = [];
  private error: string | null = null;
  private readonly peers = new Map<DataModel, Peer>();
  private test: Test | null = null;
  private last: Record<string, unknown> | null = null;
  private endedAt = 0;
  private stopped = false;
  private readonly key: string;

  constructor(private readonly opts: HeadlessBridgeOptions) {
    this.key = `Stagehand:${opts.route}`;
  }

  private log(m: string): void {
    this.opts.log?.(`headless: ${m}`);
  }

  status(): HeadlessStatus {
    return {
      error: this.error,
      studios: this.seen.map((s) => ({ name: placeNameOf(s), placeId: s.placeId, mode: s.mode, used: s.id === this.studio?.id })),
    };
  }

  /** Headless Studios that are open and not in use here. */
  others(): HeadlessStudio[] {
    return this.seen.filter((s) => s.id !== this.studio?.id);
  }

  private connection(): Promise<StudioMcp> {
    this.mcp ??= this.opts
      .connect(() => {
        this.mcp = null;
        for (const p of [...this.peers.values()]) this.lost(p, "Studio's MCP server exited");
      })
      .catch((e) => {
        this.mcp = null;
        throw e;
      });
    return this.mcp;
  }

  /** List the open headless Studios and attach to the one `choose` returns, if any. Never throws. */
  async open(choose: (studios: HeadlessStudio[]) => HeadlessStudio | undefined): Promise<void> {
    try {
      const mcp = await this.connection();
      this.seen = await mcp.studios();
      this.error = null;
      const wanted = choose(this.seen);
      if (!wanted) {
        if (!this.studio) await this.disconnect();
        return;
      }
      if (this.studio?.id === wanted.id && this.peers.has("Edit")) return;
      if (this.studio) await this.leave("another Studio was chosen");
      this.studio = wanted;
      await this.inject("Edit", { role: "edit" });
      const deadline = Date.now() + ATTACH_TIMEOUT_MS;
      while (this.peers.has("Edit") && !this.peers.get("Edit")!.nodeId && Date.now() < deadline) await new Promise((r) => setTimeout(r, 20));
      if (!this.peers.get("Edit")?.nodeId) throw new Error(`the node injected into ${placeNameOf(wanted)} did not attach`);
      this.log(`attached to ${placeNameOf(wanted)}`);
    } catch (e) {
      this.error = (e as Error).message;
      this.log(this.error);
    }
  }

  async stop(): Promise<void> {
    this.stopped = true;
    await this.leave("the daemon released it");
    await this.disconnect();
  }

  private async disconnect(): Promise<void> {
    const mcp = this.mcp;
    this.mcp = null;
    await (await mcp?.catch(() => null))?.close().catch(() => {});
  }

  /** Remove the injected nodes and forget the Studio. */
  private async leave(reason: string): Promise<void> {
    const peers = [...this.peers.values()];
    this.peers.clear();
    for (const p of peers) {
      p.mailbox.close();
      if (p.nodeId) this.opts.registry.drop(p.nodeId, reason);
    }
    const studio = this.studio;
    this.studio = null;
    this.test = null;
    if (!studio || !this.mcp) return;
    const mcp = await this.mcp.catch(() => null);
    await Promise.all(peers.map((p) => mcp?.execute(studio.id, p.on, `local box = _G[${JSON.stringify(this.key)}] if box then box:stop() end`, 3_000).catch(() => {})));
  }

  // ---- nodes ----------------------------------------------------------------

  private async inject(on: DataModel, args: Record<string, unknown>): Promise<void> {
    const studio = this.studio!;
    const mcp = await this.connection();
    const json = JSON.stringify({ key: this.key, ...args });
    await mcp.execute(
      studio.id,
      on,
      `${this.opts.bundle()}\nreturn __require(__root.Headless).start(game:GetService("HttpService"):JSONDecode(${luauString(json)}))`,
      INJECT_TIMEOUT_MS,
    );
    const peer: Peer = {
      on,
      nodeId: null,
      mailbox: new Mailbox({
        key: this.key,
        execute: async (code, timeoutMs) => (await this.connection()).execute(studio.id, on, code, timeoutMs),
        onMessage: (msg) => this.onMessage(peer, msg),
        onLost: (reason) => this.lost(peer, reason),
      }),
    };
    this.peers.set(on, peer);
    peer.mailbox.start();
  }

  private onMessage(peer: Peer, msg: Record<string, unknown>): void {
    if (msg.t !== "req") return;
    const at = String(msg.path ?? "");
    const body = msg.body as Record<string, unknown> | undefined;
    // An unpublished place is called "Game" here; its file name is what tells it apart.
    if (at === "/attach" && body && this.studio) body.placeName = placeNameOf(this.studio);
    const sink: NodeSink = { kind: "studiomcp", push: (nodeId, command) => this.push(peer, nodeId, command) };
    const out = handleNodeRequest(this.opts.registry, String(msg.method ?? "POST"), at, body, sink, (m) => this.log(m));
    if (at === "/attach" && out.status === 200) peer.nodeId = (out.data as { nodeId: string }).nodeId;
    if (msg.ack === "commit" && out.status !== 410 && out.status < 500) return;
    if (!peer.mailbox.isClosed) peer.mailbox.send({ t: "res", rid: msg.rid ?? null, status: out.status, data: out.data });
  }

  private lost(peer: Peer, reason: string): void {
    if (this.peers.get(peer.on) !== peer) return;
    this.peers.delete(peer.on);
    peer.mailbox.close();
    this.log(`${peer.on} node lost: ${reason}`);
    if (peer.nodeId) this.opts.registry.drop(peer.nodeId, `its DataModel closed (${reason})`);
    if (peer.on === "Edit") {
      this.studio = null; // found again by the next look when it is still open
      this.test = null;
    } else if (peer.on === "Server" && this.test) this.testEnded(this.test, true, "ended in Studio");
  }

  // ---- commands -------------------------------------------------------------

  private push(peer: Peer, nodeId: string, command: Command): void {
    const own = this.own(peer, command);
    if (!own) return peer.mailbox.send({ t: "cmd", command });
    own.then(
      (result) => this.answer(nodeId, command, { ok: true, result }),
      (e: unknown) => this.answer(nodeId, command, { ok: false, error: StagehandError.from(e).toObject() }),
    );
  }

  private answer(nodeId: string, command: Command, r: { ok: true; result: unknown } | { ok: false; error: ErrorObject }): void {
    try {
      this.opts.registry.result({ node: nodeId, commandId: command.id, ok: r.ok, result: r.ok ? r.result : undefined, error: r.ok ? undefined : r.error });
    } catch {
      /* the node was dropped, or the command timed out */
    }
  }

  /** Commands the daemon answers itself; null for everything the node handles. */
  private own(peer: Peer, command: Command): Promise<unknown> | null {
    switch (command.type) {
      case "progress":
        return Promise.resolve({}); // nobody is watching
      case "launcher_status":
        return Promise.resolve({ current: this.test && { ...this.test, port: null, route: this.opts.route }, last: this.last });
      case "launch_session":
        return this.launch(command.params as Partial<Test>);
      case "end_session":
        return this.end();
      case "add_players":
        return Promise.reject(new StagehandError("SESSION_ERROR", "a headless Studio cannot add players to a test"));
      default:
        return null;
    }
  }

  private async launch(p: Partial<Test>): Promise<unknown> {
    const studio = this.studio;
    if (!studio || !p.sessionId || !p.mode) throw new StagehandError("SESSION_ERROR", "the headless Studio is gone");
    if ((p.players ?? 0) > 1) {
      throw new StagehandError(
        "SESSION_ERROR",
        "a headless Studio can only test with one player (Studio refuses multiplayer tests there); open the place in a normal Studio window for this test, or lower session.players",
      );
    }
    const other = () => {
      if (this.test) throw new StagehandError("SESSION_ERROR", `Studio is already running test session ${this.test.sessionId} for the daemon on route ${this.opts.route}`);
    };
    other();
    const mcp = await this.connection();
    const mode = async () => (await mcp.studios()).find((s) => s.id === studio.id)?.mode ?? "Edit";
    let now = await mode();
    // A test of ours that just ended is shown as running for a few seconds more.
    while (now !== "Edit" && Date.now() < this.endedAt + STOPPING_WAIT_MS) {
      await new Promise((r) => setTimeout(r, 200));
      now = await mode();
    }
    if (now !== "Edit") throw new StagehandError("SESSION_ERROR", `the headless Studio is already in ${now} mode, started by something else; stop that test first`);
    other(); // one may have started while Studio was asked
    const test: Test = { sessionId: p.sessionId, mode: p.mode, players: p.players ?? 0, startedAt: Math.round(Date.now() / 1000) };
    this.test = test;
    void this.startTest(mcp, studio, test);
    return { accepted: true };
  }

  /**
   * Run mode is a Play test without its player: `RunService:Run()` works in a headless Studio, but stopping it
   * does not restore the place.
   */
  private async startTest(mcp: StudioMcp, studio: HeadlessStudio, test: Test): Promise<void> {
    try {
      await this.startPlay(mcp, studio.id);
      if (this.test !== test) return;
      if (test.players === 0) await mcp.execute(studio.id, "Server", REMOVE_PLAYERS, INJECT_TIMEOUT_MS);
      const args = { sessionId: test.sessionId, players: test.players, mode: test.mode };
      await Promise.all([this.inject("Server", { role: "server", ...args }), test.players > 0 ? this.inject("Client", { role: "client", ...args }) : null]);
    } catch (e) {
      if (this.test !== test) return;
      const why = (e as Error).message;
      this.log(`test ${test.sessionId} did not start: ${why}`);
      this.testEnded(test, false, `Studio test failed: ${why}`);
      await mcp.play(studio.id, false).catch(() => {});
    }
  }

  /** Studio refuses a new test for a moment after the last one was stopped. */
  private async startPlay(mcp: StudioMcp, studio: string): Promise<void> {
    for (const deadline = Date.now() + STOPPING_WAIT_MS; ; await new Promise((r) => setTimeout(r, 250))) {
      try {
        return await mcp.play(studio, true);
      } catch (e) {
        if (!/hasn't finished/i.test((e as Error).message) || Date.now() > deadline) throw e;
      }
    }
  }

  private end(): Promise<unknown> {
    const test = this.test;
    const studio = this.studio;
    if (!test || !studio) return Promise.resolve({ ended: false, via: null, reason: "no test of this daemon is running in the headless Studio" });
    // Answer first: stopping closes the DataModel of the node that was asked.
    setImmediate(async () => {
      try {
        await (await this.connection()).play(studio.id, false);
        this.testEnded(test, true, "ended by the daemon");
      } catch (e) {
        this.log(`stopping the test failed: ${(e as Error).message}`);
      }
    });
    return Promise.resolve({ ended: true, via: "start_stop_play" });
  }

  private testEnded(test: Test, ok: boolean, reason: string): void {
    if (this.test !== test) return;
    this.test = null;
    this.endedAt = Date.now();
    const elapsedMs = Date.now() - test.startedAt * 1000;
    this.last = { sessionId: test.sessionId, ok, result: reason, endedAt: Math.round(Date.now() / 1000), elapsedMs };
    for (const on of ["Server", "Client"] as const) {
      const p = this.peers.get(on);
      this.peers.delete(on);
      p?.mailbox.close();
      if (p?.nodeId) this.opts.registry.drop(p.nodeId, "the test ended");
    }
    const edit = this.peers.get("Edit")?.nodeId;
    if (edit && !this.stopped) this.opts.registry.report(edit, { type: "session.ended", sessionId: test.sessionId, ok, reason, elapsedMs });
  }
}

/** The Studio a daemon may use: the one asked for, or one that clearly belongs to the project. */
export function chooseHeadless(studios: HeadlessStudio[], wanted: string | null, score: (place: { placeId: number; placeName: string }) => number): HeadlessStudio | undefined {
  const place = (s: HeadlessStudio) => ({ placeId: s.placeId, placeName: placeNameOf(s) });
  if (wanted) return studios.find((s) => matchesPlace(wanted, place(s)));
  return studios.find((s) => score(place(s)) > 0);
}
