// Node registry, per-node command queues and result correlation (docs/protocol.md).
import {
  type AttachRequest,
  type AttachResponse,
  BROKER_VERSION,
  type Command,
  type CommandType,
  EVENT_FLUSH_MS,
  NODE_EXPIRY_MS,
  type NodeEvent,
  POLL_TIMEOUT_MS,
  type ResultRequest,
  type Role,
  type SessionPlayer,
  StagehandError,
} from "./protocol.js";
import { type PlaceHints, placeScore } from "./places.js";

export interface NodeInfo {
  nodeId: string;
  role: Role;
  placeId: number;
  placeName: string;
  sessionId: string | null;
  playerName: string | null;
  userId: number | null;
  playerIndex: number | null;
  pluginVersion: string;
  transport: "http" | "remote" | "native" | "studiomcp";
  instanceId: string | null;
  orphan: boolean;
  attachedAt: number;
  lastSeen: number;
  catalogHash: string | null;
}

interface PendingCommand {
  command: Command;
  timeoutMs: number;
  startGraceMs: number;
  started: boolean;
  resolve: (v: unknown) => void;
  reject: (e: StagehandError) => void;
  timer: NodeJS.Timeout | null;
  cleanup: () => void;
}

/**
 * Push delivery for a node that is not long-polling (native channel). `push` hands the command to the
 * transport, which owns ordering, retry and durability; it only throws when the node can no longer be reached.
 */
export interface NodeSink {
  /** Which transport the node came in over (default `native`). */
  kind?: "native" | "studiomcp";
  push(nodeId: string, command: Command): void;
}

interface Waiter {
  /** Returns false when the poll connection is already gone. */
  deliver: (cmd: Command | null) => boolean;
  timer: NodeJS.Timeout;
}

/** Accepted terminal result kept briefly so a retry after a lost acknowledgement is idempotent. */
interface Receipt {
  fingerprint: string;
  expiresAt: number;
}

const RECEIPT_LIMIT = 256;
const RECEIPT_TTL_MS = 30_000;

function fingerprintResult(req: ResultRequest): string {
  return JSON.stringify([req.ok, req.result ?? null, req.error ?? null]);
}

interface NodeRecord {
  info: NodeInfo;
  queue: PendingCommand[];
  inflight: Map<string, PendingCommand>;
  receipts: Map<string, Receipt>;
  waiter: Waiter | null;
  lastSeq: number;
  sink: NodeSink | null;
}

export type RegistryEvent =
  | { kind: "attached"; node: NodeInfo; replaced: string | null }
  | { kind: "detached"; node: NodeInfo; reason: string }
  | { kind: "event"; node: NodeInfo; event: NodeEvent }
  | { kind: "renumbered"; sessionId: string; players: SessionPlayer[] };

export interface SendOptions {
  /** Daemon-side timeout measured from delivery to the node. */
  timeoutMs?: number;
  signal?: AbortSignal;
  /**
   * When true, `signal` only withdraws a command that has not been delivered yet; once delivered the
   * caller is responsible for cancelling it on the node (e.g. with a `cancel` command).
   */
  abortQueuedOnly?: boolean;
  /**
   * Time the node may take to start work after delivery. When set, `timeoutMs` runs from the node's
   * start signal (`markStarted`) instead of from delivery, and a node that never starts fails with its own message.
   */
  startGraceMs?: number;
}

export interface RegistryOptions {
  pollTimeoutMs?: number;
  expiryMs?: number;
  eventFlushMs?: number;
  /** How long an accepted result stays acknowledgeable for identical retries (ms). */
  receiptTtlMs?: number;
  /** How often expiry is checked (ms). */
  sweepMs?: number;
  /** Prefix for command ids; scopes them to one daemon (native routes) so a redelivery is never ambiguous. */
  idPrefix?: string;
}

/** Commands that are not serialized per type: parallel branches on one node run their segments concurrently. */
const CONCURRENT_TYPES = new Set<CommandType>(["run_segment", "cancel", "ping"]);

export class NodeRegistry {
  readonly pollTimeoutMs: number;
  readonly expiryMs: number;
  readonly eventFlushMs: number;
  readonly receiptTtlMs: number;
  private readonly nodes = new Map<string, NodeRecord>();
  private readonly listeners = new Set<(e: RegistryEvent) => void>();
  private readonly sessionPlayers = new Map<string, SessionPlayer[]>();
  private readonly endedSessions = new Set<string>();
  private nodeCounter = 0;
  private commandCounter = 0;
  private sweeper: NodeJS.Timeout | null = null;
  private preferredPlace: string | null = null;
  private placeHints: PlaceHints | null = null;
  /** The Studio in use: later calls stay with it even when another Studio attaches after it. */
  private pinned: { key: string; placeId: number; placeName: string } | null = null;
  private readonly idPrefix: string;

  constructor(opts: RegistryOptions = {}) {
    this.idPrefix = opts.idPrefix ? `${opts.idPrefix}.` : "";
    this.receiptTtlMs = opts.receiptTtlMs ?? RECEIPT_TTL_MS;
    this.pollTimeoutMs = opts.pollTimeoutMs ?? POLL_TIMEOUT_MS;
    this.expiryMs = opts.expiryMs ?? NODE_EXPIRY_MS;
    this.eventFlushMs = opts.eventFlushMs ?? EVENT_FLUSH_MS;
    const sweepMs = opts.sweepMs ?? Math.min(5_000, Math.max(50, Math.floor(this.expiryMs / 4)));
    this.sweeper = setInterval(() => this.sweep(), sweepMs);
    this.sweeper.unref();
  }

  close(): void {
    if (this.sweeper) clearInterval(this.sweeper);
    this.sweeper = null;
    for (const id of [...this.nodes.keys()]) this.detach(id, "broker shutting down");
  }

  on(listener: (e: RegistryEvent) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  private emit(e: RegistryEvent): void {
    for (const l of [...this.listeners]) {
      try {
        l(e);
      } catch (err) {
        process.stderr.write(`[stagehand] listener error: ${String(err)}\n`);
      }
    }
  }

  // ---- queries -------------------------------------------------------------

  list(): NodeInfo[] {
    return [...this.nodes.values()].map((r) => ({ ...r.info }));
  }

  get(nodeId: string): NodeInfo | undefined {
    const r = this.nodes.get(nodeId);
    return r ? { ...r.info } : undefined;
  }

  has(nodeId: string): boolean {
    return this.nodes.has(nodeId);
  }

  /** Studio to prefer when several edit nodes are attached (placeId or place-name substring). */
  setPreferredPlace(place: string | null): void {
    this.preferredPlace = place && place.trim() ? place.trim() : null;
    const pin = this.pinned;
    if (pin && this.preferredPlace && !matchesPlace(this.preferredPlace, pin)) this.pinned = null;
  }

  getPreferredPlace(): string | null {
    return this.preferredPlace;
  }

  /** What the project says about its place; breaks ties between several open Studios. */
  setPlaceHints(hints: PlaceHints | null): void {
    this.placeHints = hints;
  }

  /** Stay with this Studio from now on (it hosts the current session). */
  pinEdit(node: NodeInfo): void {
    this.pinned = { key: node.instanceId ?? node.nodeId, placeId: node.placeId, placeName: node.placeName };
  }

  /** Edit nodes, newest attach first, with the one tools use (see `findEdit`) marked. */
  edits(): Array<NodeInfo & { selected: boolean }> {
    const chosen = this.findEdit();
    return this.list()
      .filter((n) => n.role === "edit")
      .reverse()
      .map((n) => ({ ...n, selected: n.nodeId === chosen?.nodeId }));
  }

  /**
   * The Studio to use: the given place, else the one in use, the preferred place (--place or a tool's `place`),
   * the one that matches the project, and last the newest. Newest first within each step, because a reloaded
   * plugin gets a new instanceId and its stale predecessor lingers until it expires.
   */
  findEdit(placeId?: number | null): NodeInfo | undefined {
    const edits = this.list()
      .filter((n) => n.role === "edit")
      .reverse(); // Map keeps insertion (= attach) order
    if (edits.length < 2) return edits[0];
    const pin = this.pinned;
    const pinned =
      pin &&
      (edits.find((n) => (n.instanceId ?? n.nodeId) === pin.key) ??
        edits.find((n) => n.placeId === pin.placeId && n.placeName === pin.placeName));
    if (placeId != null && pinned?.placeId !== placeId) {
      const same = edits.find((n) => n.placeId === placeId);
      if (same) return same;
    }
    if (pinned) return pinned;
    const preferred = this.preferredPlace;
    const asked = preferred ? edits.find((n) => matchesPlace(preferred, n)) : undefined;
    if (asked) return asked;
    const best = Math.max(...edits.map((n) => placeScore(this.placeHints, n)));
    return edits.find((n) => placeScore(this.placeHints, n) === best);
  }

  /** How well a place fits the project (see `placeScore`). */
  scorePlace(place: { placeId: number; placeName: string }): number {
    return placeScore(this.placeHints, place);
  }

  /** Does the Studio `findEdit` returns satisfy the preferred place (true when none is set)? */
  preferredAttached(): boolean {
    const p = this.preferredPlace;
    return !p || this.list().some((n) => n.role === "edit" && matchesPlace(p, n));
  }

  findServer(sessionId: string): NodeInfo | undefined {
    return this.list().find((n) => n.role === "server" && n.sessionId === sessionId && !n.orphan);
  }

  findClient(sessionId: string, playerIndex: number): NodeInfo | undefined {
    return this.list().find(
      (n) => n.role === "client" && n.sessionId === sessionId && n.playerIndex === playerIndex && !n.orphan,
    );
  }

  clients(sessionId: string): NodeInfo[] {
    return this.list()
      .filter((n) => n.role === "client" && n.sessionId === sessionId && !n.orphan)
      .sort((a, b) => (a.playerIndex ?? 99) - (b.playerIndex ?? 99));
  }

  sessionNodes(sessionId: string): NodeInfo[] {
    return this.list().filter((n) => n.sessionId === sessionId);
  }

  getSessionPlayers(sessionId: string): SessionPlayer[] | undefined {
    return this.sessionPlayers.get(sessionId);
  }

  /** Mark a session ended: its nodes become orphans and are no longer dispatched to. */
  markSessionEnded(sessionId: string): void {
    this.endedSessions.add(sessionId);
    this.sessionPlayers.delete(sessionId);
    for (const r of this.nodes.values()) {
      if (r.info.sessionId === sessionId) r.info.orphan = true;
    }
  }

  /** Drop one node (e.g. a stray server after end_session). */
  drop(nodeId: string, reason: string): void {
    if (this.nodes.has(nodeId)) this.detach(nodeId, reason);
  }

  /** Drop every node of one transport kind (the daemon closed that transport). */
  dropTransport(kinds: Array<NodeInfo["transport"]>, reason: string): void {
    for (const r of [...this.nodes.values()]) if (kinds.includes(r.info.transport)) this.detach(r.info.nodeId, reason);
  }

  /** Drop every node of a session (e.g. after end_session). */
  dropSession(sessionId: string, reason: string): void {
    for (const r of [...this.nodes.values()]) {
      if (r.info.sessionId === sessionId) this.detach(r.info.nodeId, reason);
    }
  }

  // ---- attach --------------------------------------------------------------

  attach(req: AttachRequest, sink?: NodeSink): AttachResponse {
    const now = Date.now();
    // Re-attach key: instanceId when sent, else {role, sessionId, userId} or {role:"edit", placeId}.
    const prev = [...this.nodes.values()].find((r) => {
      const i = r.info;
      if (req.instanceId != null || i.instanceId != null) return i.instanceId === req.instanceId;
      if (i.role !== req.role) return false;
      if (req.role === "edit") return i.placeId === req.placeId;
      return i.sessionId === req.sessionId && i.userId === req.userId;
    });
    let playerIndex: number | null = null;
    let replaced: string | null = null;
    if (prev) {
      playerIndex = prev.info.playerIndex;
      replaced = prev.info.nodeId;
      this.detach(prev.info.nodeId, "replaced by re-attach; its in-flight and queued commands are lost");
    }
    // A node that reports a session the daemon already ended (e.g. a stale re-attach after 410)
    // is a plain orphan: it keeps no session id, so it is never counted among that session's nodes.
    const sessionEnded = req.sessionId != null && this.endedSessions.has(req.sessionId);
    const orphan = req.role !== "edit" && (req.sessionId == null || sessionEnded);
    if (req.role === "client" && !orphan && req.sessionId) {
      const players = this.sessionPlayers.get(req.sessionId);
      const fromReady = players ? matchPlayer(players, req.userId, req.playerName) : -1;
      if (fromReady >= 0) playerIndex = fromReady + 1;
      else if (playerIndex == null) playerIndex = this.nextFreeIndex(req.sessionId);
    }
    const nodeId = `n_${++this.nodeCounter}`;
    const info: NodeInfo = {
      nodeId,
      role: req.role,
      placeId: req.placeId,
      placeName: req.placeName,
      sessionId: req.role === "edit" || sessionEnded ? null : req.sessionId,
      playerName: req.playerName,
      userId: req.userId,
      playerIndex: req.role === "client" ? playerIndex : null,
      pluginVersion: req.pluginVersion,
      transport: req.transport,
      instanceId: req.instanceId,
      orphan,
      attachedAt: now,
      lastSeen: now,
      catalogHash: null,
    };
    if (sink) info.transport = sink.kind ?? "native";
    this.nodes.set(nodeId, {
      info,
      queue: [],
      inflight: new Map(),
      receipts: new Map(),
      waiter: null,
      lastSeq: 0,
      sink: sink ?? null,
    });
    this.emit({ kind: "attached", node: { ...info }, replaced });
    return {
      nodeId,
      playerIndex: info.playerIndex,
      pollTimeoutMs: this.pollTimeoutMs,
      eventFlushMs: this.eventFlushMs,
      brokerVersion: BROKER_VERSION,
    };
  }

  private nextFreeIndex(sessionId: string): number {
    const used = new Set(
      [...this.nodes.values()]
        .filter((r) => r.info.role === "client" && r.info.sessionId === sessionId)
        .map((r) => r.info.playerIndex),
    );
    let i = 1;
    while (used.has(i)) i++;
    return i;
  }

  private detach(nodeId: string, reason: string, code = "SESSION_ERROR"): void {
    const r = this.nodes.get(nodeId);
    if (!r) return;
    this.nodes.delete(nodeId);
    if (r.waiter) {
      clearTimeout(r.waiter.timer);
      r.waiter.deliver(null);
      r.waiter = null;
    }
    const base = `node ${nodeId} (${r.info.role}) ${reason}`;
    // A pushed command may have run even though its node vanished: say so instead of implying a clean failure.
    const delivered = r.sink
      ? new StagehandError(code, `${base}; interrupted, outcome unknown`, { interrupted: true })
      : null;
    const err = new StagehandError(code, base);
    for (const p of r.queue) {
      p.cleanup();
      p.reject(err);
    }
    for (const p of r.inflight.values()) {
      p.cleanup();
      p.reject(delivered ?? err);
    }
    r.queue = [];
    r.inflight.clear();
    this.emit({ kind: "detached", node: { ...r.info }, reason });
  }

  private sweep(): void {
    const now = Date.now();
    for (const r of [...this.nodes.values()]) {
      if (r.waiter) continue; // currently long-polling = alive
      if (r.sink) continue; // native: liveness is the channel's, owned by the bridge
      if (now - r.info.lastSeen > this.expiryMs) this.detach(r.info.nodeId, "expired (no poll)");
    }
  }

  private findReceipt(r: NodeRecord, commandId: string): Receipt | null {
    const receipt = r.receipts.get(commandId);
    if (!receipt) return null;
    if (receipt.expiresAt < Date.now()) {
      r.receipts.delete(commandId);
      return null;
    }
    return receipt;
  }

  private touch(nodeId: string): NodeRecord {
    const r = this.nodes.get(nodeId);
    if (!r) throw new StagehandError("UNKNOWN_NODE", `unknown node ${nodeId}; re-attach`);
    r.info.lastSeen = Date.now();
    return r;
  }

  // ---- poll ----------------------------------------------------------------

  /**
   * Register a long-poll. `deliver` is called exactly once with a command or null (timeout after
   * `waitMs`, clamped to [0, pollTimeoutMs]; default pollTimeoutMs). Throws UNKNOWN_NODE for an
   * unknown node. Returns a cancel function for a closed connection.
   */
  poll(nodeId: string, deliver: (cmd: Command | null) => boolean, waitMs?: number): () => void {
    const holdMs = Math.min(Math.max(waitMs ?? this.pollTimeoutMs, 0), this.pollTimeoutMs);
    const r = this.touch(nodeId);
    if (r.waiter) {
      // A newer poll supersedes the old one.
      clearTimeout(r.waiter.timer);
      r.waiter.deliver(null);
      r.waiter = null;
    }
    const waiter: Waiter = {
      deliver,
      timer: setTimeout(() => {
        if (r.waiter === waiter) r.waiter = null;
        r.info.lastSeen = Date.now();
        deliver(null);
      }, holdMs),
    };
    r.waiter = waiter;
    this.pump(r);
    return () => {
      if (r.waiter === waiter) {
        clearTimeout(waiter.timer);
        r.waiter = null;
        r.info.lastSeen = Date.now();
      }
    };
  }

  private pump(r: NodeRecord): void {
    if (r.sink) return this.pushAll(r, r.sink);
    if (!r.waiter) return;
    const busy = new Set<CommandType>([...r.inflight.values()].map((p) => p.command.type));
    const idx = r.queue.findIndex((p) => CONCURRENT_TYPES.has(p.command.type) || !busy.has(p.command.type));
    if (idx < 0) return;
    const p = r.queue[idx]!;
    const waiter = r.waiter;
    clearTimeout(waiter.timer);
    r.waiter = null;
    if (!waiter.deliver(p.command)) return; // connection gone; keep command queued
    r.queue.splice(idx, 1);
    r.inflight.set(p.command.id, p);
    this.armTimer(r, p);
  }

  /** Native nodes: push every command the per-type serialization allows, immediately. */
  private pushAll(r: NodeRecord, sink: NodeSink): void {
    const busy = new Set<CommandType>([...r.inflight.values()].map((p) => p.command.type));
    for (let i = 0; i < r.queue.length; ) {
      const p = r.queue[i]!;
      if (!CONCURRENT_TYPES.has(p.command.type) && busy.has(p.command.type)) {
        i++;
        continue;
      }
      try {
        sink.push(r.info.nodeId, p.command);
      } catch (e) {
        // The route is gone; the bridge detaches the node, which rejects what is queued.
        process.stderr.write(`[stagehand] push to ${r.info.nodeId} failed: ${String(e)}\n`);
        return;
      }
      r.queue.splice(i, 1);
      r.inflight.set(p.command.id, p);
      busy.add(p.command.type);
      this.armTimer(r, p);
    }
  }

  private armTimer(r: NodeRecord, p: PendingCommand): void {
    if (p.timer) clearTimeout(p.timer);
    p.timer = null;
    const waitingForStart = p.startGraceMs > 0 && !p.started;
    const ms = waitingForStart ? p.startGraceMs : p.timeoutMs;
    if (!(ms > 0 && Number.isFinite(ms))) return;
    p.timer = setTimeout(() => {
      if (!r.inflight.delete(p.command.id)) return;
      p.cleanup();
      p.reject(
        new StagehandError(
          "TIMEOUT",
          waitingForStart
            ? `${p.command.type} ${p.command.id} was delivered to ${r.info.nodeId} but the node did not start it within ${ms}ms`
            : `${p.command.type} ${p.command.id} on ${r.info.nodeId} got no result within ${ms}ms of starting`,
        ),
      );
      this.pump(r);
    }, ms);
  }

  /** The node reported it began a delivered command: its result timeout now runs from here. */
  markStarted(nodeId: string, match: (cmd: Command) => boolean): void {
    const r = this.nodes.get(nodeId);
    if (!r) return;
    for (const p of r.inflight.values()) {
      if (p.started || !match(p.command)) continue;
      p.started = true;
      if (p.startGraceMs > 0) this.armTimer(r, p);
    }
  }

  // ---- send / result -------------------------------------------------------

  send(nodeId: string, type: CommandType, params: unknown, opts: SendOptions = {}): Promise<unknown> {
    const r = this.nodes.get(nodeId);
    if (!r) return Promise.reject(new StagehandError("UNKNOWN_NODE", `node ${nodeId} is not attached`));
    if (opts.signal?.aborted) return Promise.reject(new StagehandError("CANCELLED", `${type} aborted`));
    const id = `${this.idPrefix}c_${++this.commandCounter}`;
    return new Promise<unknown>((resolve, reject) => {
      const onAbort = () => {
        const qi = r.queue.indexOf(p);
        if (qi < 0 && opts.abortQueuedOnly) return;
        if (qi >= 0) r.queue.splice(qi, 1);
        r.inflight.delete(id);
        p.cleanup();
        reject(new StagehandError("CANCELLED", `${type} ${id} aborted by daemon`));
        this.pump(r);
      };
      const p: PendingCommand = {
        command: { id, type, params },
        timeoutMs: opts.timeoutMs ?? 0,
        startGraceMs: opts.startGraceMs ?? 0,
        started: false,
        resolve,
        reject,
        timer: null,
        cleanup: () => {
          if (p.timer) clearTimeout(p.timer);
          p.timer = null;
          opts.signal?.removeEventListener("abort", onAbort);
        },
      };
      opts.signal?.addEventListener("abort", onAbort, { once: true });
      r.queue.push(p);
      this.pump(r);
    });
  }

  result(req: ResultRequest): void {
    const r = this.touch(req.node);
    const p = r.inflight.get(req.commandId);
    if (!p) {
      // A retry of a result whose acknowledgement was lost: same contents succeed, different contents conflict.
      const receipt = this.findReceipt(r, req.commandId);
      if (receipt) {
        if (receipt.fingerprint === fingerprintResult(req)) return;
        throw new StagehandError(
          "BAD_REQUEST",
          `commandId ${req.commandId} already has a different committed result`,
          { httpStatus: 409 },
        );
      }
      throw new StagehandError("BAD_REQUEST", `unknown commandId ${req.commandId}`, { httpStatus: 404 });
    }
    r.inflight.delete(req.commandId);
    r.receipts.set(req.commandId, { fingerprint: fingerprintResult(req), expiresAt: Date.now() + this.receiptTtlMs });
    while (r.receipts.size > RECEIPT_LIMIT) r.receipts.delete(r.receipts.keys().next().value as string);
    p.cleanup();
    if (req.ok) p.resolve(req.result ?? null);
    else
      p.reject(
        StagehandError.from(req.error ?? { code: "INTERNAL", message: `${p.command.type} failed without error` }),
      );
    this.pump(r);
  }

  // ---- events --------------------------------------------------------------

  events(nodeId: string, events: NodeEvent[]): number {
    const r = this.touch(nodeId);
    const sorted = [...events].sort((a, b) => a.seq - b.seq);
    for (const ev of sorted) {
      if (ev.seq <= r.lastSeq) continue;
      r.lastSeq = ev.seq;
      if (ev.type === "node.ready" && typeof ev.catalogHash === "string") r.info.catalogHash = ev.catalogHash;
      if (ev.type === "session.ready") this.onSessionReady(r, ev);
      this.emit({ kind: "event", node: { ...r.info }, event: ev });
    }
    return r.lastSeq;
  }

  /** An event about a node that its transport reports on the node's behalf. */
  report(nodeId: string, event: { type: string } & Record<string, unknown>): void {
    const r = this.nodes.get(nodeId);
    if (r) this.emit({ kind: "event", node: { ...r.info }, event: { seq: 0, t: 0, ...event } });
  }

  private onSessionReady(r: NodeRecord, ev: NodeEvent): void {
    const sessionId = (typeof ev.sessionId === "string" ? ev.sessionId : null) ?? r.info.sessionId;
    if (!sessionId || r.info.role !== "server" || r.info.orphan) return;
    const players: SessionPlayer[] = Array.isArray(ev.players)
      ? (ev.players as unknown[]).flatMap((p) => {
          if (!p || typeof p !== "object") return [];
          const o = p as Record<string, unknown>;
          return [{ name: String(o.name ?? ""), userId: Number(o.userId ?? 0) }];
        })
      : [];
    this.sessionPlayers.set(sessionId, players);
    this.renumber(sessionId, players);
    this.emit({ kind: "renumbered", sessionId, players });
  }

  /** Server-confirmed renumbering: playerIndex = i  <=>  players[i-1] (match by userId, then name). */
  private renumber(sessionId: string, players: SessionPlayer[]): void {
    const clients = [...this.nodes.values()].filter(
      (x) => x.info.role === "client" && x.info.sessionId === sessionId,
    );
    const taken = new Set<number>();
    const unmatched: NodeRecord[] = [];
    for (const c of clients) {
      const i = matchPlayer(players, c.info.userId, c.info.playerName, taken);
      if (i >= 0) {
        c.info.playerIndex = i + 1;
        taken.add(i);
      } else unmatched.push(c);
    }
    let next = players.length;
    for (const c of unmatched) c.info.playerIndex = ++next;
  }
}

/** `place` is a placeId or a case-insensitive part of the place name. */
export function matchesPlace(place: string, n: { placeId: number; placeName: string }): boolean {
  if (/^\d+$/.test(place) && n.placeId === Number(place)) return true;
  return (n.placeName ?? "").toLowerCase().includes(place.toLowerCase());
}

function matchPlayer(
  players: SessionPlayer[],
  userId: number | null,
  name: string | null,
  taken: Set<number> = new Set(),
): number {
  if (userId != null) {
    const i = players.findIndex((p, k) => !taken.has(k) && p.userId === userId);
    if (i >= 0) return i;
  }
  if (name != null) {
    const i = players.findIndex((p, k) => !taken.has(k) && p.name === name);
    if (i >= 0) return i;
  }
  return -1;
}
