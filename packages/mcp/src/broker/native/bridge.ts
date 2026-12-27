// Native transport: this daemon's side of the Studio plugin channel (docs/protocol.md "Native transport").
//
// One authenticated pipe per Edit PID, one channel session per Stagehand Edit plugin generation. The Edit
// plugin multiplexes its own node plus every playtest peer (server, clients) over that session; this class
// turns the session's messages into the same attach/result/events operations the HTTP broker serves and
// pushes registry commands back. Liveness of native nodes is the pipe and endpoint lifecycle, never poll expiry.
import { randomBytes } from "node:crypto";
import type { NodeRegistry, NodeSink } from "../nodes.js";
import type { Command } from "../protocol.js";
import { handleNodeRequest } from "../rpc.js";
import { type ChannelApi, Link, type LinkSnapshot } from "./link.js";

/** The slice of `rml-assistant-bridge/plugin-channels` this module uses (tests substitute a fake). */
export interface PluginChannelsLike extends ChannelApi {
  readonly credential: string;
  readonly instance: string;
  discover(): Promise<Array<{ endpoint: string; name: string }>>;
  open(endpoint: string, key: string): Promise<string>;
  onChanged(fn: (channel: string) => void): () => void;
  onLost(fn: (error: Error) => void): () => void;
  disconnect(): void;
}

export interface ChannelSdk {
  listInstances(): Promise<Array<{ pid: number }>>;
  connect(pid: number, credential?: string): Promise<PluginChannelsLike>;
  /** Run `native_windows` requests (list or arrange Studio's own panels); absent when the bridge has none. */
  windows?(pid: number, requests: Array<Record<string, unknown>>): Promise<Array<Record<string, unknown>>>;
  /** Give up any process the SDK keeps; it starts again on the next call. */
  dispose?(): void;
}

export const ENDPOINT_NAME = "stagehand";
export const NATIVE_WIRE_VERSION = 1;

type TargetState = "connecting" | "no-endpoint" | "linked" | "lost" | "failed";

interface Target {
  pid: number;
  state: TargetState;
  api: PluginChannelsLike | null;
  credential: string | null;
  instance: string | null;
  endpoint: { endpoint: string; name: string } | null;
  link: Link | null;
  keySeq: number;
  key: string | null;
  nodes: Set<string>;
  edit: Record<string, unknown> | null;
  lastError: string | null;
  lostAt: number | null;
  graceTimer: NodeJS.Timeout | null;
  linkedAt: number;
  retryAt: number;
  backoffMs: number;
  offChanged: (() => void) | null;
  offLost: (() => void) | null;
  busy: boolean;
}

export interface NativeStatusTarget {
  pid: number;
  state: TargetState;
  instance: string | null;
  endpointGeneration: string | null;
  handle: string | null;
  link: LinkSnapshot | null;
  nodes: string[];
  edit: Record<string, unknown> | null;
  lastError: string | null;
}

export interface NativeStatus {
  transport: "native";
  route: string;
  available: boolean;
  error: string | null;
  targets: NativeStatusTarget[];
  /** Studios whose pipe did not accept this daemon. */
  refused: Array<{ pid: number; reason: string }>;
}

export interface NativeBridgeOptions {
  registry: NodeRegistry;
  route: string;
  sdk: ChannelSdk | null;
  sdkError?: string | null;
  version: string;
  log?: (m: string) => void;
  /** Interval of the discovery loop (ms). */
  pollMs?: number;
  /** How long nodes of a dropped pipe survive before they are detached as interrupted (ms). */
  graceMs?: number;
  linkRetryBaseMs?: number;
}

export class NativeBridge {
  readonly route: string;
  private readonly targets = new Map<number, Target>();
  private readonly cooldown = new Map<number, number>();
  /** Studios that refused the connection, and why (shown by stagehand_status). */
  private readonly refusals = new Map<number, string>();
  /** Only this Studio is connected while set: each accepts few connections, and other agents need them too. */
  private focused: number | null = null;
  private timer: NodeJS.Timeout | null = null;
  private listing: Promise<void> | null = null;
  /** Work in progress per Studio, so one that hangs holds up no other. */
  private readonly pending = new Map<number, Promise<void>>();
  private stopped = false;
  private readonly pollMs: number;
  private readonly graceMs: number;
  private readonly unsub: () => void;

  constructor(private readonly opts: NativeBridgeOptions) {
    this.route = opts.route;
    this.pollMs = opts.pollMs ?? 2_000;
    this.graceMs = opts.graceMs ?? 30_000;
    this.unsub = opts.registry.on((e) => {
      if (e.kind === "detached") for (const t of this.targets.values()) t.nodes.delete(e.node.nodeId);
    });
  }

  static newRoute(): string {
    return `r${randomBytes(5).toString("hex")}`;
  }

  private log(m: string): void {
    this.opts.log?.(`native: ${m}`);
  }

  start(): void {
    if (!this.opts.sdk) return;
    this.timer = setInterval(() => void this.tick(), this.pollMs);
    this.timer.unref();
    void this.tick();
  }

  async stop(): Promise<void> {
    this.stopped = true;
    this.unsub();
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    await this.listing;
    await Promise.all([...this.targets.values()].map((t) => this.dropTarget(t, "the daemon released its Studio connections")));
    this.opts.sdk?.dispose?.();
  }

  status(): NativeStatus {
    return {
      transport: "native",
      route: this.route,
      available: this.opts.sdk != null,
      error: this.opts.sdk ? null : (this.opts.sdkError ?? "channel SDK unavailable"),
      targets: [...this.targets.values()].map((t) => ({
        pid: t.pid,
        state: t.state,
        instance: t.instance,
        endpointGeneration: t.endpoint?.endpoint ?? null,
        handle: t.link?.handle ?? null,
        link: t.link?.snapshot() ?? null,
        nodes: [...t.nodes],
        edit: t.edit,
        lastError: t.lastError,
        // the resume credential is deliberately never reported
      })),
      refused: [...this.refusals].map(([pid, reason]) => ({ pid, reason })),
    };
  }

  /** Is any Edit plugin linked over the channel right now? */
  hasLink(): boolean {
    for (const t of this.targets.values()) if (t.state === "linked" && t.link && !t.link.isClosed) return true;
    return false;
  }

  /** Is an Edit plugin that linked less than `ms` ago still to attach its node? */
  attaching(ms: number): boolean {
    const since = Date.now() - ms;
    for (const t of this.targets.values()) if (t.state === "linked" && t.nodes.size === 0 && t.linkedAt > since) return true;
    return false;
  }

  /** The Studio process that hosts a node, when it came in over this bridge. */
  pidOf(nodeId: string): number | null {
    for (const t of this.targets.values()) if (t.nodes.has(nodeId)) return t.pid;
    return null;
  }

  /** Keep only the connection to this Studio (null: look at all of them again). */
  focus(pid: number | null): void {
    this.focused = pid;
  }

  /** Tell every linked Edit plugin a session is expected (attach mode: something else launches the test). */
  announce(sessionId: string, mode: string, players: number): void {
    for (const t of this.targets.values()) {
      if (t.state === "linked" && t.link && !t.link.isClosed) t.link.enqueue({ t: "expect", sessionId, mode, players }, 0);
    }
  }

  // ---- discovery ------------------------------------------------------------

  /** One discovery round. Resolves when every Studio was dealt with; a hung one can take long. */
  async tick(): Promise<void> {
    this.listing ??= this.discoverAll().finally(() => {
      this.listing = null;
    });
    await this.listing;
    await Promise.all(this.pending.values());
  }

  /** List the Studios and start what each of them needs. */
  private async discoverAll(): Promise<void> {
    const sdk = this.opts.sdk;
    if (!sdk || this.stopped) return;
    let pids: number[];
    try {
      pids = (await sdk.listInstances()).map((i) => i.pid);
    } catch (e) {
      // Not knowing which Studios run is no evidence that they closed: keep the targets and ask again.
      this.log(`cannot list Studio instances: ${(e as Error).message}`);
      return;
    }
    if (this.stopped) return;
    for (const pid of this.refusals.keys()) if (!pids.includes(pid)) this.refusals.delete(pid);
    if (this.focused !== null && !pids.includes(this.focused)) this.focused = null;
    for (const t of [...this.targets.values()]) {
      if (!pids.includes(t.pid)) await this.dropTarget(t, "Studio process exited");
      else if (this.focused !== null && t.pid !== this.focused) await this.dropTarget(t, "another Studio is in use");
    }
    if (this.focused !== null) pids = [this.focused];
    const now = Date.now();
    for (const pid of pids) {
      if (this.pending.has(pid)) continue;
      const t = this.targets.get(pid);
      let work: Promise<void> | null = null;
      if (!t) work = (this.cooldown.get(pid) ?? 0) > now ? null : this.connect(pid);
      else if (t.busy || t.retryAt > now) continue;
      else if (t.state === "lost") work = this.reconnect(t);
      else if (t.state === "no-endpoint" || t.state === "linked") work = this.refresh(t);
      if (work) this.pending.set(pid, work.finally(() => this.pending.delete(pid)));
    }
  }

  private newTarget(pid: number): Target {
    const t: Target = {
      pid,
      state: "connecting",
      api: null,
      credential: null,
      instance: null,
      endpoint: null,
      link: null,
      keySeq: 0,
      key: null,
      nodes: new Set(),
      edit: null,
      lastError: null,
      lostAt: null,
      graceTimer: null,
      linkedAt: 0,
      retryAt: 0,
      backoffMs: 500,
      offChanged: null,
      offLost: null,
      busy: false,
    };
    this.targets.set(pid, t);
    return t;
  }

  private async connect(pid: number): Promise<void> {
    const sdk = this.opts.sdk!;
    let api: PluginChannelsLike;
    try {
      api = await sdk.connect(pid);
    } catch (e) {
      // Not an Edit pipe, an older bridge, or Studio still starting: look again later.
      this.cooldown.set(pid, Date.now() + 15_000);
      this.refusals.set(pid, (e as Error).message);
      this.log(`pid ${pid}: no native channel (${(e as Error).message})`);
      return;
    }
    if (this.stopped) return api.disconnect();
    this.refusals.delete(pid);
    const t = this.newTarget(pid);
    t.busy = true;
    try {
      this.bind(t, api);
      this.log(`pid ${pid}: connected (instance ${api.instance})`);
      await this.discoverAndLink(t);
    } catch (e) {
      t.lastError = (e as Error).message;
      if (t.state === "connecting") t.state = "no-endpoint"; // later rounds look again
    } finally {
      t.busy = false;
    }
  }

  private bind(t: Target, api: PluginChannelsLike): void {
    t.offChanged?.();
    t.offLost?.();
    t.api = api;
    t.credential = api.credential;
    t.instance = api.instance;
    t.offChanged = api.onChanged((handle) => {
      if (t.link && t.link.handle === handle) t.link.wake();
    });
    t.offLost = api.onLost((err) => this.onLost(t, api, err));
  }

  private async refresh(t: Target): Promise<void> {
    t.busy = true;
    try {
      await this.discoverAndLink(t);
    } catch (e) {
      t.lastError = (e as Error).message;
    } finally {
      t.busy = false;
    }
  }

  private async discoverAndLink(t: Target): Promise<void> {
    const api = t.api;
    if (!api) return;
    const ep = (await api.discover()).find((e) => e.name === ENDPOINT_NAME) ?? null;
    if (t.link && t.link.isClosed) await this.teardownLink(t, t.link.snapshot().lastError ?? "channel closed");
    if (t.link && t.endpoint && (!ep || ep.endpoint !== t.endpoint.endpoint)) {
      await this.teardownLink(t, ep ? "plugin generation replaced" : "plugin endpoint disappeared");
    }
    if (!ep) {
      t.state = "no-endpoint";
      t.endpoint = null;
      return;
    }
    if (t.link) return; // same generation, already linked
    const key = `${ENDPOINT_NAME}-${this.route}${t.keySeq ? `-${t.keySeq}` : ""}`;
    t.keySeq++;
    const handle = await api.open(ep.endpoint, key);
    if (this.targets.get(t.pid) !== t) return void api.close(handle).catch(() => {}); // dropped meanwhile
    t.key = key;
    t.endpoint = ep;
    t.link = new Link({
      handle,
      api,
      log: (m) => this.log(m),
      retryBaseMs: this.opts.linkRetryBaseMs,
      onMessage: (m) => this.onMessage(t, m),
      onFatal: (reason) => void this.teardownLink(t, `channel failed: ${reason}`),
    });
    t.state = "linked";
    t.linkedAt = Date.now();
    t.lastError = null;
    this.log(`pid ${t.pid}: linked to the Stagehand Edit plugin (endpoint ${ep.endpoint}, handle ${handle})`);
    t.link.enqueue({ t: "hello", v: NATIVE_WIRE_VERSION, route: this.route, version: this.opts.version }, 0);
    t.link.wake();
  }

  // ---- loss and reconnect ---------------------------------------------------

  private onLost(t: Target, api: PluginChannelsLike, err: Error): void {
    if (t.api !== api || this.stopped) return;
    t.api = null;
    t.offChanged?.();
    t.offLost?.();
    t.offChanged = t.offLost = null;
    t.lastError = err.message;
    if (t.state === "linked" || t.state === "no-endpoint") {
      t.state = "lost";
      t.lostAt = Date.now();
      t.link?.suspend();
      t.retryAt = Date.now() + 300;
      t.backoffMs = 500;
      this.log(`pid ${t.pid}: pipe lost (${err.message}); keeping nodes for ${this.graceMs}ms`);
      t.graceTimer = setTimeout(() => void this.dropTarget(t, `pipe lost for ${this.graceMs}ms: ${err.message}`), this.graceMs);
      t.graceTimer.unref();
    }
  }

  private async reconnect(t: Target): Promise<void> {
    const sdk = this.opts.sdk!;
    t.busy = true;
    try {
      let api: PluginChannelsLike;
      try {
        api = await sdk.connect(t.pid, t.credential ?? undefined);
      } catch (e) {
        t.lastError = (e as Error).message;
        t.backoffMs = Math.min(t.backoffMs * 2, 5_000);
        t.retryAt = Date.now() + t.backoffMs;
        return;
      }
      if (t.instance && api.instance !== t.instance) {
        // Studio restarted under the same PID reuse, or its bridge did: everything in flight is gone.
        api.disconnect();
        await this.dropTarget(t, "Studio bridge instance changed (restart)");
        return;
      }
      if (t.graceTimer) clearTimeout(t.graceTimer);
      t.graceTimer = null;
      t.lostAt = null;
      this.bind(t, api);
      t.state = "linked";
      this.log(`pid ${t.pid}: pipe re-established`);
      const link = t.link;
      await this.discoverAndLink(t);
      if (link && t.link === link) {
        // same generation: re-open is idempotent and returns the old handle; replay unread inbound, retry in-flight bytes
        const handle = await api.open(t.endpoint!.endpoint, t.key!);
        if (handle !== link.handle) await this.teardownLink(t, "channel handle changed on reconnect");
        else link.resume(api);
      }
    } finally {
      t.busy = false;
    }
  }

  private async teardownLink(t: Target, reason: string): Promise<void> {
    const link = t.link;
    t.link = null;
    for (const id of [...t.nodes]) this.opts.registry.drop(id, reason);
    t.nodes.clear();
    t.edit = null;
    if (link) {
      this.log(`pid ${t.pid}: link closed (${reason})`);
      // A Studio that hangs does not answer the close; the pipe is dropped after it anyway.
      await Promise.race([link.close(), new Promise((r) => setTimeout(r, 1_000).unref())]);
    }
  }

  private async dropTarget(t: Target, reason: string): Promise<void> {
    if (t.graceTimer) clearTimeout(t.graceTimer);
    t.graceTimer = null;
    t.offChanged?.();
    t.offLost?.();
    await this.teardownLink(t, reason);
    t.api?.disconnect();
    this.targets.delete(t.pid);
    this.cooldown.set(t.pid, Date.now() + 2_000);
  }

  // ---- messages -------------------------------------------------------------

  private onMessage(t: Target, msg: Record<string, unknown>): void {
    switch (msg.t) {
      case "welcome":
        t.edit = { ...msg };
        delete t.edit.t;
        this.log(`pid ${t.pid}: plugin welcomed (place ${String(msg.placeId)} ${String(msg.placeName ?? "")})`);
        return;
      case "req":
        return this.onRequest(t, msg);
      case "gone": {
        const node = typeof msg.node === "string" ? msg.node : null;
        if (node && t.nodes.has(node)) this.opts.registry.drop(node, `peer disconnected: ${String(msg.reason ?? "connection closed")}`);
        return;
      }
      default:
        this.log(`pid ${t.pid}: ignoring message ${String(msg.t)}`);
    }
  }

  private onRequest(t: Target, msg: Record<string, unknown>): void {
    const rid = String(msg.rid ?? "");
    const method = String(msg.method ?? "POST");
    const path = String(msg.path ?? "");
    const link = t.link;
    if (!link) return;
    let body: unknown = msg.body;
    if (typeof body === "string") {
      try {
        body = JSON.parse(body);
      } catch {
        body = undefined;
      }
    }
    let out;
    const nodeInBody = body && typeof body === "object" ? (body as { node?: unknown }).node : undefined;
    if (path !== "/attach" && typeof nodeInBody === "string" && !t.nodes.has(nodeInBody)) {
      out = { status: 410, data: { error: { code: "UNKNOWN_NODE", message: `unknown node ${nodeInBody}; re-attach` } } };
    } else {
      const sink: NodeSink = {
        push: (nodeId: string, command: Command) => {
          if (link.isClosed) throw new Error(`channel ${link.handle} is closed`);
          link.enqueue({ t: "cmd", node: nodeId, command }, command.type === "cancel" ? 0 : 1);
        },
      };
      out = handleNodeRequest(this.opts.registry, method, path, body, sink, (m) => this.log(m));
      if (path === "/attach" && out.status === 200) t.nodes.add((out.data as { nodeId: string }).nodeId);
    }
    // Replies to round trips are always sent; a commit-acknowledged request only hears back when it failed in a
    // way the node must react to (unknown node → re-attach).
    if (msg.ack !== "commit" || out.status === 410 || out.status >= 500) {
      link.enqueue({ t: "res", rid, node: nodeInBody ?? null, status: out.status, data: out.data }, 0);
    }
  }
}
