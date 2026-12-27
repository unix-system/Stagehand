// Wires broker, catalog, sessions, runner and stores together.
import path from "node:path";
import { BrokerServer } from "./broker/http.js";
import { TestPanels } from "./broker/native/panels.js";
import { NativeBridge, type NativeStatus } from "./broker/native/bridge.js";
import { type LoadedSdk, loadChannelSdk } from "./broker/native/sdk.js";
import { NodeRegistry, type RegistryOptions } from "./broker/nodes.js";
import { readPlaceHints } from "./broker/places.js";
import { chooseHeadless, HeadlessBridge, placeNameOf, readBundle } from "./broker/studiomcp/bridge.js";
import { connectStudioMcp, type StudioMcp } from "./broker/studiomcp/client.js";
import { BROKER_VERSION, DEFAULT_PORT, PORT_RANGE, StagehandError } from "./broker/protocol.js";
import { RunManager } from "./engine/run.js";
import { SessionManager, type SessionManagerOptions } from "./engine/sessions.js";
import { Catalog, type CatalogEntry } from "./spec/catalog.js";
import { RunsStore } from "./store/runs.js";
import { TestsStore } from "./store/tests.js";

export interface DaemonOptions {
  root: string;
  port?: number;
  host?: string;
  /** Studio to drive when several are attached: placeId or a case-insensitive substring of the place name. */
  place?: string;
  registry?: RegistryOptions;
  sessions?: Omit<SessionManagerOptions, "port" | "log">;
  /**
   * Hold no port and no Studio connection until a tool needs Studio (`ensureStudio`), and give both up again
   * after `releaseAfterMs` without use. The CLI runs like this; without it `start()` opens everything at once.
   */
  lazy?: boolean;
  /** Lazy mode: idle time before the transports are closed (default 10 minutes, 0 = never). */
  releaseAfterMs?: number;
  /** Lazy mode: how long the first call that needs Studio waits for a plugin to find the HTTP broker. */
  discoverMs?: number;
  settleMs?: number;
  cancelGraceMs?: number;
  catalogTimeoutMs?: number;
  /** `native` = Studio plugin channel only (no HTTP broker), `http` = HTTP broker only, `auto` = both (default). */
  transport?: TransportMode;
  /** Channel SDK override (tests); default is located by `loadChannelSdk`. */
  channelSdk?: LoadedSdk;
  /** Lazy `auto` mode: how to reach Studio's MCP server (tests), or false to leave headless Studios alone. */
  studioMcp?: ((onClose: () => void) => Promise<StudioMcp>) | false;
  /** Lazy `auto` mode: the packed plugin for headless Studios (tests). */
  headlessBundle?: () => string;
  nativePollMs?: number;
  nativeGraceMs?: number;
  log?: (msg: string) => void;
}

export type TransportMode = "native" | "http" | "auto";

/** An idle daemon gives its port to another one that found none free. */
const YIELD_AFTER_MS = 60_000;
/** Finding and linking the open Studios takes under a second when they respond. */
const NATIVE_LOOK_MS = 4_000;
/** A linked Edit plugin attaches its node within a second or two; its first connection takes the longest. */
const NATIVE_ATTACH_MS = 4_000;
/** Starting Studio's MCP server, listing the headless Studios and injecting a node takes one to three seconds. */
const HEADLESS_LOOK_MS = 10_000;
/** The plugin looks for new ports every 2 s, or every 10 s while its native hub is in use. */
const HTTP_DISCOVER_MS = 12_000;

export class Daemon {
  readonly root: string;
  readonly registry: NodeRegistry;
  readonly broker: BrokerServer;
  readonly catalog: Catalog;
  readonly sessions: SessionManager;
  readonly runs: RunManager;
  readonly tests: TestsStore;
  readonly runsStore: RunsStore;
  readonly place: string | null;
  readonly transport: TransportMode;
  /** Names this daemon in Studio test args and on native channels; stable for the process. */
  readonly route: string;
  native: NativeBridge | null = null;
  headless: HeadlessBridge | null = null;
  nativeError: string | null = null;
  brokerError: string | null = null;
  /** How the native pipes are reached (null until the channel SDK loaded). */
  nativeVia: LoadedSdk["via"] | null = null;
  readonly lazy: boolean;
  private lastUsed = Date.now();
  private nativeSdk: LoadedSdk["sdk"] = null;
  private panels: TestPanels | null = null;
  private opening: Promise<void> | null = null;
  private httpOpenedAt = 0;
  private idleTimer: NodeJS.Timeout | null = null;
  private stopped = false;
  private readonly catalogFetches = new Map<string, Promise<void>>();
  private readonly log: (msg: string) => void;
  private readonly catalogTimeoutMs: number;
  private readonly opts: DaemonOptions;

  constructor(opts: DaemonOptions) {
    this.opts = opts;
    this.root = path.resolve(opts.root);
    this.log = opts.log ?? ((m) => process.stderr.write(`[stagehand] ${m}\n`));
    this.catalogTimeoutMs = opts.catalogTimeoutMs ?? 5_000;
    // The CLI defaults to `auto`; embedding code (tests) gets the HTTP broker alone unless it asks for more.
    this.transport = opts.transport ?? "http";
    this.lazy = opts.lazy ?? false;
    this.route = NativeBridge.newRoute();
    this.registry = new NodeRegistry({
      ...opts.registry,
      idPrefix: opts.registry?.idPrefix ?? (this.transport === "http" ? undefined : this.route),
    });
    this.place = opts.place?.trim() || null;
    this.registry.setPreferredPlace(this.place);
    this.registry.setPlaceHints(readPlaceHints(this.root));
    this.catalog = Catalog.load();
    const port = opts.port ?? DEFAULT_PORT;
    this.sessions = new SessionManager(this.registry, {
      ...opts.sessions,
      port,
      route: this.transport === "http" ? null : this.route,
      routeLinked: () => this.transport === "native" || (this.native?.hasLink() ?? false),
      announce: (sessionId, mode, players) => this.native?.announce(sessionId, mode, players),
      beforeLaunch: async (players) => {
        this.focusStudio(players);
        await this.openFallback();
      },
      log: this.log,
    });
    this.tests = new TestsStore(this.root);
    this.runsStore = new RunsStore(this.root);
    this.runs = new RunManager({
      registry: this.registry,
      catalog: this.catalog,
      sessions: this.sessions,
      runs: this.runsStore,
      awaitCatalogs: (ids, force) => this.awaitCatalogs(ids, force),
      log: this.log,
      settleMs: opts.settleMs,
      cancelGraceMs: opts.cancelGraceMs,
    });
    this.broker = new BrokerServer({
      registry: this.registry,
      port,
      host: opts.host,
      log: (m) => this.log(m),
      health: () => ({
        sessions: this.sessions.list(),
        activeRun: this.runs.active()?.summary() ?? null,
        // Tells a plugin that this daemon is (about to be) reachable natively, so it leaves the port alone.
        // A lazy daemon opens its port only after native found nothing, so there only a link counts.
        route: this.advertisesRoute() ? this.route : null,
        root: this.root,
        ...(this.lazy ? { idleMs: this.idleMs() } : {}),
      }),
      onYield: () => {
        if (!this.lazy || this.busy() || this.idleMs() < YIELD_AFTER_MS) return false;
        this.log("giving this port to another daemon; it is opened again when a tool needs Studio");
        setImmediate(() => this.httpClosed("the daemon gave its port to another one"));
        return true;
      },
    });
    this.registry.on((e) => {
      if (e.kind === "event" && e.event.type === "node.ready") this.fetchCatalog(e.node.nodeId, true);
      // Games register their hooks from scripts that may start after the node attached: re-read every
      // node of the session once the server says it is ready.
      if (e.kind === "event" && e.event.type === "session.ready" && typeof e.event.sessionId === "string") {
        for (const n of this.registry.sessionNodes(e.event.sessionId)) this.fetchCatalog(n.nodeId, true);
      }
      if (e.kind === "attached" && e.node.role === "client" && e.node.sessionId === this.sessions.current()?.sessionId) void this.panels?.reveal();
      if (e.kind === "detached") {
        this.catalog.removeLive(e.node.nodeId);
        this.catalogFetches.delete(e.node.nodeId);
      }
    });
  }

  private advertisesRoute(): boolean {
    if (this.transport === "http" || !this.native) return false;
    return this.lazy ? this.native.hasLink() : this.nativeError === null;
  }

  /** Time since a tool last needed Studio (0 while a session or run is going). */
  idleMs(): number {
    return this.busy() ? 0 : Date.now() - this.lastUsed;
  }

  private busy(): boolean {
    const s = this.sessions.current();
    return (s != null && s.state !== "ended") || this.runs.active() != null || this.opening != null;
  }

  /** Start the configured transports. Native failures are reported (stagehand_status) but never fatal in `auto`. */
  async start(): Promise<number> {
    if (this.transport !== "http") await this.startNative();
    if (this.transport === "native") {
      // No HTTP broker at all: nothing listens, scans or polls over HttpService.
      this.sessions.setPort(0);
      return 0;
    }
    return this.openHttp();
  }

  private async openHttp(): Promise<number> {
    if (this.broker.listening) return this.broker.port;
    try {
      const port = await this.broker.listen();
      this.brokerError = null;
      this.httpOpenedAt = Date.now();
      this.sessions.setPort(port);
      this.log(`broker listening on http://127.0.0.1:${port}/v1 (root ${this.root})`);
      return port;
    } catch (e) {
      this.brokerError = (e as NodeJS.ErrnoException).code === "EADDRINUSE" ? await this.describePortHolders() : (e as Error).message;
      this.log(`broker failed to start: ${this.brokerError}`);
      throw e;
    }
  }

  private async describePortHolders(): Promise<string> {
    const first = this.opts.port ?? DEFAULT_PORT;
    const who = new Map<string, number[]>();
    for (const { port, health: h } of await this.broker.holders()) {
      const what = !h
        ? "another program"
        : h.root === undefined
          ? "a Stagehand daemon of an older version, which keeps its port until it exits"
          : `the daemon of ${h.root} (${h.activeRun ? "running a test" : `idle for ${Math.round((h.idleMs ?? 0) / 1000)}s`})`;
      who.set(what, [...(who.get(what) ?? []), port]);
    }
    const holders = [...who].map(([what, ports]) => `${ports.join(", ")}: ${what}`).join("; ");
    return `every port in ${first}..${first + PORT_RANGE - 1} is in use (${holders}). Close a client that no longer needs its daemon, or set --port or STAGEHAND_PORT to another range`;
  }

  private httpClosed(reason: string): void {
    this.sessions.setPort(0);
    this.registry.dropTransport(["http", "remote"], reason);
  }

  /** A test is about to start: give back the connections to the Studios it does not run in, and watch for its windows. */
  private focusStudio(players: number): void {
    const edit = this.registry.findEdit();
    const pid = edit && this.native?.pidOf(edit.nodeId);
    if (this.lazy && pid) this.native?.focus(pid);
    const sdk = this.nativeSdk;
    this.panels = pid && players > 0 && sdk?.windows ? new TestPanels({ sdk, pid, players, log: this.log }) : null;
  }

  /** Native test peers fall back to HTTP when their channel fails, so a launch needs the port open too. */
  private async openFallback(): Promise<void> {
    if (!this.lazy || this.transport !== "auto" || this.registry.findEdit()?.transport === "studiomcp") return;
    await this.openHttp().catch(() => {}); // reported by stagehand_status; the native link carries the test
  }

  /**
   * Called by every tool that needs Studio (`all`: it wants to see every open one). A lazy daemon opens its transports here: the native channel
   * first, and the HTTP broker only when no suitable Studio answered there. Never throws; the caller finds out
   * from the registry, and `nodeHint` explains what is missing.
   */
  async ensureStudio(all = false): Promise<void> {
    this.lastUsed = Date.now();
    if (!this.lazy || this.stopped) return;
    if ((all || !this.studioReady()) && !this.busy()) this.native?.focus(null);
    if (this.studioReady()) return;
    this.opening ??= this.openTransports()
      .catch((e) => this.log(`opening the Studio transports failed: ${(e as Error).message}`))
      .finally(() => {
        this.opening = null;
        this.lastUsed = Date.now();
      });
    await this.opening;
  }

  /**
   * Choose the Studio for this call and the ones after it (`place`: a placeId or part of the place name), then
   * connect. A place that was asked for, here or with --place, is never swapped for another open Studio.
   */
  async useStudio(place?: string): Promise<void> {
    const before = this.registry.getPreferredPlace();
    if (place?.trim()) this.registry.setPreferredPlace(place);
    await this.ensureStudio();
    const wanted = this.registry.getPreferredPlace();
    const open = [
      ...this.registry.edits().map((e) => `"${e.placeName}" (${e.placeId})`),
      ...(this.headless?.others() ?? []).map((s) => `"${placeNameOf(s)}" (headless)`),
    ];
    if (!wanted || this.registry.preferredAttached() || (!place && !open.length)) return;
    this.registry.setPreferredPlace(before);
    throw new StagehandError(
      "SESSION_ERROR",
      `no attached Studio matches ${place ? `place "${wanted}"` : `the configured place "${wanted}" (--place)`}; ${open.length ? `open: ${open.join(", ")}. Open that place, or pass place to use another Studio` : "no Studio is attached"}`,
    );
  }

  private studioReady(): boolean {
    return this.registry.findEdit() !== undefined && this.registry.preferredAttached();
  }

  private async openTransports(): Promise<void> {
    this.armIdleTimer();
    if (this.transport !== "http") {
      if (!this.native) await this.startNative();
      // A Studio that hangs keeps the round going; wait for it no longer than for a healthy one.
      let looked = false;
      void this.native?.tick().then(() => (looked = true));
      await this.waitForStudio(NATIVE_LOOK_MS, () => looked);
      if (this.native?.attaching(NATIVE_ATTACH_MS)) await this.waitForStudio(NATIVE_ATTACH_MS, () => !this.native?.attaching(NATIVE_ATTACH_MS));
      if (this.transport === "native" || this.studioReady()) return;
    }
    let looking = true;
    void this.openHeadless().then(() => (looking = false));
    await this.openHttp().catch(() => {});
    const budget = this.opts.discoverMs ?? HTTP_DISCOVER_MS;
    const from = Date.now();
    const until = this.broker.listening ? Math.max(Math.min(1_000, budget), this.httpOpenedAt + budget - Date.now()) : 0;
    await this.waitForStudio(Math.max(until, HEADLESS_LOOK_MS), () => !looking && Date.now() >= from + until);
  }

  /** A headless Studio is only used when asked for, or when its place is the project's: it may be another agent's. */
  private async openHeadless(): Promise<void> {
    if (this.transport !== "auto" || this.opts.studioMcp === false) return;
    this.headless ??= new HeadlessBridge({
      registry: this.registry,
      route: this.route,
      connect: this.opts.studioMcp ?? connectStudioMcp,
      bundle: this.opts.headlessBundle ?? readBundle,
      log: this.log,
    });
    await this.headless.open((studios) => chooseHeadless(studios, this.registry.getPreferredPlace(), (p) => this.registry.scorePlace(p)));
  }

  /** Wait for a suitable Studio, at most `ms` or until `settled` says that none is on its way any more. */
  private waitForStudio(ms: number, settled = () => false): Promise<void> {
    if (this.studioReady()) return Promise.resolve();
    return new Promise<void>((resolve) => {
      const done = () => {
        clearTimeout(timer);
        clearInterval(poll);
        off();
        resolve();
      };
      const timer = setTimeout(done, ms);
      const check = () => {
        if (this.studioReady() || settled()) done();
      };
      const poll = setInterval(check, 50); // `settled` changes without a registry event
      const off = this.registry.on(check);
    });
  }

  private armIdleTimer(): void {
    if (this.idleTimer) return;
    const after = this.opts.releaseAfterMs ?? 600_000;
    this.idleTimer = setInterval(() => {
      const idle = this.idleMs();
      if (after > 0 && idle >= after) return void this.release().catch(() => {});
      // The native link serves this daemon: the port is only a fallback for tests.
      if (this.transport === "auto" && idle >= YIELD_AFTER_MS && this.broker.listening && this.native?.hasLink()) {
        void this.broker.close();
        this.httpClosed("the native channel is in use");
      }
    }, Math.min(30_000, after > 0 ? Math.max(20, after / 4) : 30_000));
    this.idleTimer.unref();
  }

  /** Close the port and the pipes of an idle daemon; the next tool that needs Studio opens them again. */
  private async release(): Promise<void> {
    if (this.idleTimer) clearInterval(this.idleTimer);
    this.idleTimer = null;
    const { native, headless } = this;
    if (!native && !headless && !this.broker.listening) return;
    this.log("idle: released the port and the Studio connections");
    this.native = null;
    this.headless = null;
    await Promise.all([native?.stop(), headless?.stop()]);
    await this.broker.close();
    this.httpClosed("the daemon is idle");
  }

  private async startNative(): Promise<void> {
    const loaded = this.opts.channelSdk ?? (await loadChannelSdk(this.log));
    if (this.stopped) return loaded.sdk?.dispose?.();
    this.nativeSdk = loaded.sdk;
    this.nativeError = loaded.sdk ? null : loaded.error;
    this.nativeVia = loaded.sdk ? (loaded.via ?? "direct") : null;
    if (!loaded.sdk) this.log(`native transport unavailable: ${loaded.error}`);
    this.native = new NativeBridge({
      registry: this.registry,
      route: this.route,
      sdk: loaded.sdk,
      sdkError: loaded.error,
      version: BROKER_VERSION,
      log: this.log,
      pollMs: this.opts.nativePollMs,
      graceMs: this.opts.nativeGraceMs,
    });
    this.native.start();
    if (loaded.sdk) this.log(`native transport on (route ${this.route})`);
  }

  nativeStatus(): NativeStatus | null {
    return this.native?.status() ?? null;
  }

  async stop(): Promise<void> {
    this.stopped = true;
    if (this.idleTimer) clearInterval(this.idleTimer);
    this.idleTimer = null;
    this.sessions.close();
    await Promise.all([this.native?.stop(), this.headless?.stop()]);
    this.registry.close();
    await this.broker.close();
  }

  private fetchCatalog(nodeId: string, force = false): Promise<void> {
    const existing = this.catalogFetches.get(nodeId);
    if (existing && !force) return existing;
    const node = this.registry.get(nodeId);
    if (!node) return Promise.resolve();
    const p = this.registry
      .send(nodeId, "catalog", {}, { timeoutMs: 10_000 })
      .then((r) => {
        const entries = (r as { entries?: CatalogEntry[] } | null)?.entries;
        if (Array.isArray(entries)) this.catalog.setLive(nodeId, node.role, entries);
      })
      .catch((e) => this.log(`catalog from ${nodeId} failed: ${(e as Error).message}`));
    this.catalogFetches.set(nodeId, p);
    return p;
  }

  async awaitCatalogs(nodeIds: string[], force = false): Promise<void> {
    const all = Promise.all(nodeIds.map((id) => this.fetchCatalog(id, force)));
    await Promise.race([all, new Promise((r) => setTimeout(r, this.catalogTimeoutMs).unref())]);
  }
}
