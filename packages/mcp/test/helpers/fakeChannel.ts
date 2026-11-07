// In-memory stand-in for the roblox-assistant plugin-channel bridge plus a scripted "Edit plugin".
// Mirrors the contract in STAGEHAND_TRANSPORT.md: per-owner handles, per-direction sequences with receipt
// replay, byte-less cursors, change wakeups, pipe loss and instance identity.
import { randomBytes } from "node:crypto";
import type { ChannelSdk, PluginChannelsLike } from "../../src/broker/native/bridge.js";

interface Chan {
  owner: string;
  endpoint: string;
  key: string;
  closed: boolean;
  down: Array<{ seq: number; data: string }>; // daemon -> plugin, committed
  up: string[]; // plugin -> daemon
  upSeq: number;
}

export class FakeStudio {
  instance = "inst-1";
  generation = 1;
  hasEndpoint = true;
  readonly chans = new Map<string, Chan>();
  readonly apis = new Set<FakeApi>();
  /** Fault injection: commit the next daemon send, then drop the pipe before the receipt returns. */
  dropAfterNextSend = false;
  /** Every daemon -> plugin message the plugin side received, parsed (duplicates would show up here). */
  readonly received: Array<{ handle: string; msg: Record<string, any> }> = [];
  /** Plugin-side handler: called once per committed daemon message. */
  onDown: (handle: string, msg: Record<string, any>) => void = () => {};
  private counter = 0;
  /** Bytes allowed per send; larger sends are refused like the real channel. */
  maxSend = 1024 * 1024;

  constructor(readonly pid: number) {}

  get endpoint(): string {
    return `ep-${this.pid}-g${this.generation}`;
  }

  newHandle(): string {
    return `h${this.pid}-${++this.counter}`;
  }

  /** Plugin side: append to the daemon's inbound stream and wake it. */
  pluginSend(handle: string, msg: Record<string, unknown> | string): void {
    const c = this.chans.get(handle)!;
    c.up.push(typeof msg === "string" ? msg : JSON.stringify(msg));
    c.upSeq++;
    for (const api of this.apis) if (api.owner === c.owner) api.changed(handle);
  }

  closeFromPlugin(handle: string): void {
    this.chans.get(handle)!.closed = true;
    for (const api of this.apis) api.changed(handle);
  }

  dropPipes(): void {
    for (const api of [...this.apis]) api.lose(new Error("Studio pipe disconnected; operations may still be running"));
  }

  /** A new plugin generation: old endpoint closes with its sessions. */
  reloadPlugin(): void {
    for (const c of this.chans.values()) c.closed = true;
    this.generation++;
  }

  restart(): void {
    this.instance = `inst-${Math.random().toString(36).slice(2, 8)}`;
    this.chans.clear();
    this.dropPipes();
  }

  sdk(): ChannelSdk {
    return {
      listInstances: async () => (this.dead ? [] : [{ pid: this.pid }]),
      connect: async (pid, credential) => {
        if (pid !== this.pid || this.dead) throw new Error("no pipe");
        if (this.refuse) throw new Error("Studio does not advertise pluginChannelsV1");
        return new FakeApi(this, credential ?? randomBytes(32).toString("hex"));
      },
    };
  }

  dead = false;
  refuse = false;
}

export class FakeApi implements PluginChannelsLike {
  private changedFns = new Set<(h: string) => void>();
  private lostFns = new Set<(e: Error) => void>();
  private lostFlag = false;
  readonly instance: string;
  constructor(
    readonly studio: FakeStudio,
    readonly credential: string,
  ) {
    this.instance = studio.instance;
    studio.apis.add(this);
  }
  get owner(): string {
    return this.credential;
  }
  changed(h: string): void {
    for (const f of this.changedFns) f(h);
  }
  lose(e: Error): void {
    if (this.lostFlag) return;
    this.lostFlag = true;
    this.studio.apis.delete(this);
    for (const f of this.lostFns) f(e);
  }
  private live(): void {
    if (this.lostFlag) throw new Error("Studio disconnected");
  }
  async discover() {
    this.live();
    return this.studio.hasEndpoint ? [{ endpoint: this.studio.endpoint, name: "stagehand" }] : [];
  }
  async open(endpoint: string, key: string) {
    this.live();
    const s = this.studio;
    for (const [h, c] of s.chans) {
      if (c.owner === this.owner && c.endpoint === endpoint && c.key === key) {
        if (c.closed) throw new Error("channel closed");
        return h;
      }
    }
    if (endpoint !== s.endpoint) throw new Error("unknown endpoint generation");
    const handle = s.newHandle();
    s.chans.set(handle, { owner: this.owner, endpoint, key, closed: false, down: [], up: [], upSeq: 0 });
    return handle;
  }
  async send(channel: string, seq: number, data: string) {
    this.live();
    const c = this.studio.chans.get(channel);
    if (!c || c.owner !== this.owner) throw new Error("wrong resume credential");
    if (c.closed) throw new Error("channel closed");
    if (Buffer.byteLength(data) > this.studio.maxSend) throw new Error("message too large");
    const last = c.down[c.down.length - 1];
    const lastSeq = last?.seq ?? 0;
    if (seq === lastSeq) {
      if (last!.data !== data) throw new Error("sequence conflict");
    } else if (seq !== lastSeq + 1) throw new Error("sequence conflict");
    else {
      c.down.push({ seq, data });
      const msg = JSON.parse(data) as Record<string, any>;
      this.studio.received.push({ handle: channel, msg });
      queueMicrotask(() => this.studio.onDown(channel, msg));
    }
    if (this.studio.dropAfterNextSend) {
      this.studio.dropAfterNextSend = false;
      queueMicrotask(() => this.lose(new Error("Studio pipe disconnected; operations may still be running")));
      throw new Error("Studio pipe disconnected; operations may still be running");
    }
    return { seq, cursor: seq };
  }
  async read(channel: string, cursor: number) {
    this.live();
    const c = this.studio.chans.get(channel);
    if (!c || c.owner !== this.owner) throw new Error("wrong resume credential");
    const data = c.up[cursor];
    if (data !== undefined) return { cursor: cursor + 1, status: "running", data };
    return { cursor, status: c.closed ? "completed" : "running" };
  }
  async close(channel: string) {
    this.live();
    const c = this.studio.chans.get(channel);
    if (c && c.owner === this.owner) c.closed = true;
  }
  onChanged(fn: (h: string) => void) {
    this.changedFns.add(fn);
    return () => void this.changedFns.delete(fn);
  }
  onLost(fn: (e: Error) => void) {
    this.lostFns.add(fn);
    return () => void this.lostFns.delete(fn);
  }
  disconnect(): void {
    this.lose(new Error("Client disconnected"));
  }
}

/** A scripted Edit plugin: answers hello, executes commands via `handlers`, posts results commit-acked. */
export class FakeEdit {
  readonly commands: Array<{ node: string; id: string; type: string }> = [];
  readonly handlers: Record<string, (params: any) => unknown> = { ping: () => ({ pong: true }), catalog: () => ({ entries: [] }) };
  nodeId: string | null = null;
  handle: string | null = null;
  route: string | null = null;
  private rid = 0;
  private waiting = new Map<string, (m: Record<string, any>) => void>();
  /** When set, results are withheld (simulates a slow game action). */
  holdResults = false;
  private held: Array<() => void> = [];

  constructor(
    readonly studio: FakeStudio,
    bind = true,
  ) {
    if (bind) studio.onDown = (handle, msg) => this.onDown(handle, msg);
  }

  onDown(handle: string, msg: Record<string, any>): void {
    this.handle = handle;
    if (msg.t === "hello") {
      this.route = msg.route;
      this.studio.pluginSend(handle, { t: "welcome", v: 1, placeId: 1, placeName: "Fake" });
    } else if (msg.t === "res") this.waiting.get(msg.rid)?.(msg);
    else if (msg.t === "cmd") {
      this.commands.push({ node: msg.node, id: msg.command.id, type: msg.command.type });
      const run = () => {
        const h = this.handlers[msg.command.type];
        void this.send({ method: "POST", path: "/result", ack: "commit", body: { node: msg.node, commandId: msg.command.id, ok: true, result: h ? h(msg.command.params) : {} } });
      };
      if (this.holdResults && msg.command.type !== "catalog") this.held.push(run);
      else run();
    }
  }

  releaseResults(): void {
    this.holdResults = false;
    for (const r of this.held.splice(0)) r();
  }

  /** Send a request; `ack: "reply"` waits for the daemon's res. */
  async send(req: { method: string; path: string; body?: unknown; ack?: "reply" | "commit" }): Promise<Record<string, any> | null> {
    const rid = `q${++this.rid}`;
    const ack = req.ack ?? "reply";
    const p = ack === "reply" ? new Promise<Record<string, any>>((res) => this.waiting.set(rid, res)) : null;
    this.studio.pluginSend(this.handle!, { t: "req", rid, method: req.method, path: req.path, ack, body: JSON.stringify(req.body ?? {}) });
    return p;
  }

  async attachEdit(): Promise<string> {
    const r = await this.send({
      method: "POST",
      path: "/attach",
      body: { protocolVersion: 1, role: "edit", placeId: 1, placeName: "Fake", pluginVersion: "t", transport: "native", instanceId: `i-${Math.random()}` },
    });
    this.nodeId = r!.data.nodeId;
    return this.nodeId!;
  }

  events(events: Array<Record<string, unknown>>): Promise<unknown> {
    return this.send({ method: "POST", path: "/events", ack: "commit", body: { node: this.nodeId, events } });
  }
}

export async function until(fn: () => boolean, ms = 3000): Promise<void> {
  const t0 = Date.now();
  while (!fn()) {
    if (Date.now() - t0 > ms) throw new Error("until: timed out");
    await new Promise((r) => setTimeout(r, 10));
  }
}
