// HTTP broker (node:http, no framework) implementing docs/protocol.md endpoints.
import http from "node:http";
import type { AddressInfo } from "node:net";
import { type NodeRegistry } from "./nodes.js";
import { BROKER_VERSION, PORT_RANGE, StagehandError } from "./protocol.js";
import { badRequest, errorOutcome, handleNodeRequest } from "./rpc.js";

const MAX_BODY = 8 * 1024 * 1024;

export interface HealthExtras {
  sessions: unknown[];
  activeRun: unknown;
  /** Native route id of this daemon; lets the plugin skip an HTTP port whose daemon it already reaches natively. */
  route?: string | null;
  /** Project folder, and how long ago a tool last needed Studio: tells several daemons apart. */
  root?: string;
  idleMs?: number;
}

export interface BrokerServerOptions {
  registry: NodeRegistry;
  host?: string;
  port: number;
  health?: () => HealthExtras;
  /** Another daemon found no free port: may this one give up its own? The listener closes when it returns true. */
  onYield?: () => boolean;
  log?: (msg: string) => void;
}

/** What a port of the range answered to `/v1/health`. */
export interface PortHolder {
  port: number;
  /** null: something that is not a Stagehand daemon, or one that did not answer. */
  health: { pid?: number; root?: string; idleMs?: number; uptimeMs?: number; sessions?: unknown[]; activeRun?: unknown } | null;
}

export class BrokerServer {
  private server: http.Server | null = null;
  private readonly startedAt = Date.now();
  readonly registry: NodeRegistry;
  private readonly opts: BrokerServerOptions;
  port: number;

  constructor(opts: BrokerServerOptions) {
    this.opts = opts;
    this.registry = opts.registry;
    this.port = opts.port;
  }

  get listening(): boolean {
    return this.server !== null;
  }

  /**
   * Bind the first free port in [port, port + PORT_RANGE) so several daemons (one per MCP client) can run
   * at once; the plugin scans the same range. When all are taken, daemons that nobody is using are asked to
   * give theirs up. Port 0 means "any free port" (tests).
   */
  async listen(): Promise<number> {
    if (this.server) return this.port;
    const host = this.opts.host ?? "127.0.0.1";
    const candidates = this.opts.port === 0 ? [0] : Array.from({ length: PORT_RANGE }, (_, i) => this.opts.port + i);
    const server = this.createServer();
    if (!(await this.bindFirst(server, host, candidates))) {
      const freed = await this.askForPort(host, candidates);
      if (freed === null || !(await this.bindFirst(server, host, [freed, ...candidates]))) {
        throw Object.assign(new Error("every port of the range is in use"), { code: "EADDRINUSE" });
      }
    }
    this.server = server;
    this.port = (server.address() as AddressInfo).port;
    return this.port;
  }

  private createServer(): http.Server {
    const server = http.createServer((req, res) => {
      this.handle(req, res).catch((err) => {
        const e = StagehandError.from(err);
        sendJson(res, 500, { error: e.toObject() });
      });
    });
    server.keepAliveTimeout = 30_000;
    server.requestTimeout = 0; // long-polls
    server.headersTimeout = 60_000;
    return server;
  }

  private async bindFirst(server: http.Server, host: string, ports: number[]): Promise<boolean> {
    for (const port of ports) {
      try {
        await new Promise<void>((resolve, reject) => {
          const settle = (done: () => void) => {
            server.off("error", failed);
            server.off("listening", bound);
            done();
          };
          const failed = (e: Error) => settle(() => reject(e));
          const bound = () => settle(resolve);
          server.once("error", failed);
          server.once("listening", bound);
          server.listen(port, host);
        });
        return true;
      } catch (e) {
        if ((e as NodeJS.ErrnoException).code !== "EADDRINUSE") throw e;
      }
    }
    return false;
  }

  /** Who holds the ports of the range right now. */
  async holders(): Promise<PortHolder[]> {
    if (this.opts.port === 0) return [];
    const host = this.opts.host ?? "127.0.0.1";
    return portHolders(host, Array.from({ length: PORT_RANGE }, (_, i) => this.opts.port + i));
  }

  /** Ask idle daemons, longest idle first, to give up their port. Returns the freed port. */
  private async askForPort(host: string, ports: number[]): Promise<number | null> {
    const idle = (await portHolders(host, ports))
      .filter((h) => h.health?.idleMs !== undefined)
      .sort((a, b) => (b.health!.idleMs ?? 0) - (a.health!.idleMs ?? 0));
    for (const h of idle) {
      try {
        const res = await fetch(`http://${host}:${h.port}/v1/yield`, { method: "POST", signal: AbortSignal.timeout(2_000) });
        const body = (await res.json()) as { released?: boolean };
        if (!body.released) continue;
        this.opts.log?.(`port ${h.port} was given up by an idle daemon (${h.health?.root ?? "unknown project"})`);
        await new Promise((r) => setTimeout(r, 150)); // it closes its listener after answering
        return h.port;
      } catch {
        /* gone or busy: try the next one */
      }
    }
    return null;
  }

  async close(): Promise<void> {
    const s = this.server;
    this.server = null;
    if (!s) return;
    s.closeAllConnections?.();
    await new Promise<void>((resolve) => s.close(() => resolve()));
  }

  health(): Record<string, unknown> {
    const now = Date.now();
    const extras = this.opts.health?.() ?? { sessions: [], activeRun: null };
    return {
      ok: true,
      version: BROKER_VERSION,
      port: this.port,
      pid: process.pid,
      ...(extras.root !== undefined ? { root: extras.root } : {}),
      ...(extras.idleMs !== undefined ? { idleMs: extras.idleMs } : {}),
      route: extras.route ?? null,
      uptimeMs: now - this.startedAt,
      nodes: this.registry.list().map((n) => ({
        nodeId: n.nodeId,
        role: n.role,
        placeId: n.placeId,
        sessionId: n.sessionId,
        playerIndex: n.playerIndex,
        playerName: n.playerName,
        orphan: n.orphan,
        lastSeenMs: now - n.lastSeen,
      })),
      sessions: extras.sessions,
      activeRun: extras.activeRun,
    };
  }

  private async handle(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const url = new URL(req.url ?? "/", "http://127.0.0.1");
    const route = `${req.method ?? "GET"} ${url.pathname.replace(/\/+$/, "")}`;
    try {
      switch (route) {
        case "GET /v1/health":
          return sendJson(res, 200, this.health());
        case "POST /v1/yield": {
          const released = this.opts.onYield?.() ?? false;
          sendJson(res, 200, { released });
          if (released) res.on("finish", () => void this.close());
          return;
        }
        case "POST /v1/attach":
        case "POST /v1/result":
        case "POST /v1/events": {
          const body = await readJson(req);
          const out = handleNodeRequest(this.registry, "POST", url.pathname.replace(/^\/v1/, ""), body, undefined, this.opts.log);
          return sendJson(res, out.status, out.data);
        }
        case "GET /v1/poll": {
          const nodeId = url.searchParams.get("node");
          if (!nodeId) throw badRequest("missing ?node=");
          const waitParam = url.searchParams.get("wait");
          const waitMs = waitParam === null ? undefined : Number(waitParam);
          if (waitMs !== undefined && !Number.isFinite(waitMs)) throw badRequest("?wait= must be a number of ms");
          let done = false;
          const cancel = this.registry.poll(nodeId, (cmd) => {
            if (done) return false;
            if (res.destroyed || req.socket.destroyed) return false;
            done = true;
            if (cmd) sendJson(res, 200, { command: cmd });
            else {
              res.writeHead(204);
              res.end();
            }
            return true;
          }, waitMs);
          res.on("close", () => {
            if (!done) {
              done = true;
              cancel();
            }
          });
          return;
        }
        default:
          return sendJson(res, 404, { error: { code: "BAD_REQUEST", message: `no route ${route}` } });
      }
    } catch (err) {
      const out = errorOutcome(err);
      return sendJson(res, out.status, out.data);
    }
  }
}

async function portHolders(host: string, ports: number[]): Promise<PortHolder[]> {
  return Promise.all(
    ports.map(async (port): Promise<PortHolder> => {
      try {
        const res = await fetch(`http://${host}:${port}/v1/health`, { signal: AbortSignal.timeout(1_500) });
        const body = (await res.json()) as PortHolder["health"] & { ok?: boolean };
        return { port, health: body?.ok ? body : null };
      } catch {
        return { port, health: null };
      }
    }),
  );
}

function sendJson(res: http.ServerResponse, status: number, body: unknown): void {
  if (res.headersSent || res.destroyed) return;
  const data = JSON.stringify(body);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(data),
  });
  res.end(data);
}

async function readJson(req: http.IncomingMessage): Promise<unknown> {
  const chunks: Buffer[] = [];
  let size = 0;
  for await (const chunk of req) {
    const b = chunk as Buffer;
    size += b.length;
    if (size > MAX_BODY) throw badRequest("body too large");
    chunks.push(b);
  }
  const text = Buffer.concat(chunks).toString("utf8");
  if (!text) throw badRequest("empty body");
  try {
    return JSON.parse(text);
  } catch {
    throw badRequest("body is not valid JSON");
  }
}
