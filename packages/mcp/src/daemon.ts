// Wires broker, catalog, sessions, runner and stores together.
import path from "node:path";
import { BrokerServer } from "./broker/http.js";
import { type ChannelSdk, loadChannelSdk, NativeBridge, type NativeStatus } from "./broker/native/bridge.js";
import { NodeRegistry, type RegistryOptions } from "./broker/nodes.js";
import { BROKER_VERSION, DEFAULT_PORT, PORT_RANGE } from "./broker/protocol.js";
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
  settleMs?: number;
  cancelGraceMs?: number;
  catalogTimeoutMs?: number;
  /** `native` = Studio plugin channel only (no HTTP broker), `http` = HTTP broker only, `auto` = both (default). */
  transport?: TransportMode;
  /** Channel SDK override (tests); default is located by `loadChannelSdk`. */
  channelSdk?: { sdk: ChannelSdk | null; error: string | null };
  nativePollMs?: number;
  nativeGraceMs?: number;
  log?: (msg: string) => void;
}

export type TransportMode = "native" | "http" | "auto";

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
  nativeError: string | null = null;
  brokerError: string | null = null;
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
    this.route = NativeBridge.newRoute();
    this.registry = new NodeRegistry({
      ...opts.registry,
      idPrefix: opts.registry?.idPrefix ?? (this.transport === "http" ? undefined : this.route),
    });
    this.place = opts.place?.trim() || null;
    this.registry.setPreferredPlace(this.place);
    this.catalog = Catalog.load();
    const port = opts.port ?? DEFAULT_PORT;
    this.sessions = new SessionManager(this.registry, {
      ...opts.sessions,
      port,
      route: this.transport === "http" ? null : this.route,
      routeLinked: () => this.transport === "native" || (this.native?.hasLink() ?? false),
      announce: (sessionId, mode, players) => this.native?.announce(sessionId, mode, players),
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
        // Whenever the channel SDK loaded (a link may still be coming up; the plugin waits for it). Without
        // the SDK (WSL) the daemon is reachable over HTTP alone.
        route: this.transport !== "http" && this.nativeError === null ? this.route : null,
      }),
    });
    this.registry.on((e) => {
      if (e.kind === "event" && e.event.type === "node.ready") this.fetchCatalog(e.node.nodeId, true);
      // Games register their hooks from scripts that may start after the node attached: re-read every
      // node of the session once the server says it is ready.
      if (e.kind === "event" && e.event.type === "session.ready" && typeof e.event.sessionId === "string") {
        for (const n of this.registry.sessionNodes(e.event.sessionId)) this.fetchCatalog(n.nodeId, true);
      }
      if (e.kind === "detached") {
        this.catalog.removeLive(e.node.nodeId);
        this.catalogFetches.delete(e.node.nodeId);
      }
    });
  }

  /** Start the configured transports. Native failures are reported (stagehand_status) but never fatal in `auto`. */
  async start(): Promise<number> {
    if (this.transport !== "http") await this.startNative();
    if (this.transport === "native") {
      // No HTTP broker at all: nothing listens, scans or polls over HttpService.
      this.sessions.setPort(0);
      return 0;
    }
    try {
      const port = await this.broker.listen();
      this.sessions.setPort(port);
      this.log(`broker listening on http://127.0.0.1:${port}/v1 (root ${this.root})`);
      return port;
    } catch (e) {
      this.brokerError = (e as NodeJS.ErrnoException).code === "EADDRINUSE"
        ? `every port in ${this.broker.port}..${this.broker.port + PORT_RANGE - 1} is in use; set --port or STAGEHAND_PORT to another range`
        : (e as Error).message;
      this.log(`broker failed to start: ${this.brokerError}`);
      throw e;
    }
  }

  private async startNative(): Promise<void> {
    const loaded = this.opts.channelSdk ?? (await loadChannelSdk());
    this.nativeError = loaded.sdk ? null : loaded.error;
    if (!loaded.sdk) this.log(`native transport unavailable: ${loaded.error}`);
    this.native = new NativeBridge({
      registry: this.registry,
      route: this.route,
      sdk: loaded.sdk satisfies ChannelSdk | null,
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
    this.sessions.close();
    await this.native?.stop();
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
