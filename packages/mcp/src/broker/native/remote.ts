// The WSL side of the Windows helper (helper.ts): the ChannelSdk interface over a child's stdin and stdout.
// The helper is restarted on demand; a helper that dies looks like a lost pipe, which the bridge already
// recovers from.
import { type ChildProcess, spawn } from "node:child_process";
import { createInterface } from "node:readline";
import type { ChannelSdk, PluginChannelsLike } from "./bridge.js";

const START_TIMEOUT_MS = 15_000;
/** Pipe calls answer in milliseconds; the SDK has its own, shorter, timeouts. */
const CALL_TIMEOUT_MS = 60_000;
export const HELPER_GONE = "pipe helper disconnected";

export interface HelperOptions {
  /** node.exe as this side sees it, and the helper script and SDK as Windows sees them. */
  node: string;
  script: string;
  sdkFile: string;
  log?: (m: string) => void;
  /** Tests start the child themselves. */
  spawn?: () => ChildProcess;
}

interface Call {
  resolve: (v: unknown) => void;
  reject: (e: Error) => void;
  timer: NodeJS.Timeout;
}

interface Conn {
  changed: Set<(channel: string) => void>;
  lost: Set<(e: Error) => void>;
}

export class HelperSdk implements ChannelSdk {
  private child: ChildProcess | null = null;
  private starting: Promise<void> | null = null;
  private readonly calls = new Map<number, Call>();
  private readonly conns = new Map<number, Conn>();
  private nextId = 0;

  constructor(private readonly opts: HelperOptions) {}

  /** Start the helper if it is not running; resolves once it has loaded the SDK. */
  start(): Promise<void> {
    if (this.child) return this.starting ?? Promise.resolve();
    const child =
      this.opts.spawn?.() ??
      spawn(this.opts.node, [this.opts.script, "--stagehand-sdk", this.opts.sdkFile], { stdio: ["pipe", "pipe", "ignore"], cwd: "/mnt/c" });
    this.child = child;
    this.starting = new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => fail(new Error(`no answer within ${START_TIMEOUT_MS / 1000}s`)), START_TIMEOUT_MS);
      const fail = (e: Error) => {
        clearTimeout(timer);
        this.lose(child, e.message);
        reject(e);
      };
      child.once("error", fail);
      child.once("exit", (code) => fail(new Error(`it exited with code ${code}`)));
      child.stdin?.on("error", () => {}); // reported by exit
      createInterface({ input: child.stdout! }).on("line", (line) => {
        let msg: Record<string, unknown>;
        try {
          msg = JSON.parse(line) as Record<string, unknown>;
        } catch {
          return;
        }
        if (msg.ready) {
          clearTimeout(timer);
          resolve();
        } else if (msg.fatal) fail(new Error(String(msg.fatal)));
        else this.receive(msg);
      });
    });
    return this.starting;
  }

  dispose(): void {
    const child = this.child;
    if (!child) return;
    this.lose(child, "daemon released it");
    child.stdin?.end(); // the helper exits on its own, closing its pipes
    const kill = setTimeout(() => child.kill(), 2_000);
    kill.unref();
    child.once("exit", () => clearTimeout(kill));
    child.unref();
  }

  private lose(child: ChildProcess, why: string): void {
    if (this.child !== child) return;
    this.child = null;
    this.starting = null;
    const err = new Error(`${HELPER_GONE} (${why})`);
    for (const c of this.calls.values()) {
      clearTimeout(c.timer);
      c.reject(err);
    }
    this.calls.clear();
    const conns = [...this.conns.values()];
    this.conns.clear();
    for (const c of conns) for (const fn of c.lost) fn(err);
  }

  private receive(msg: Record<string, unknown>): void {
    if (typeof msg.id === "number") {
      const call = this.calls.get(msg.id);
      if (!call) return;
      this.calls.delete(msg.id);
      clearTimeout(call.timer);
      if (typeof msg.e === "string") call.reject(new Error(msg.e));
      else call.resolve(msg.r);
      return;
    }
    const conn = this.conns.get(Number(msg.c));
    if (!conn) return;
    if (msg.ev === "changed") for (const fn of conn.changed) fn(String(msg.h));
    if (msg.ev === "lost") {
      this.conns.delete(Number(msg.c));
      for (const fn of conn.lost) fn(new Error(String(msg.e)));
    }
  }

  private async call(m: string, ...a: unknown[]): Promise<unknown> {
    await this.start();
    const child = this.child;
    if (!child) throw new Error(HELPER_GONE);
    const id = ++this.nextId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.calls.delete(id);
        reject(new Error(`the Windows helper did not answer ${m} within ${CALL_TIMEOUT_MS / 1000}s`));
      }, CALL_TIMEOUT_MS);
      timer.unref();
      this.calls.set(id, { resolve, reject, timer });
      child.stdin!.write(`${JSON.stringify({ id, m, a })}\n`);
    });
  }

  async listInstances(): Promise<Array<{ pid: number }>> {
    return (await this.call("list")) as Array<{ pid: number }>;
  }

  async windows(pid: number, requests: Array<Record<string, unknown>>): Promise<Array<Record<string, unknown>>> {
    return (await this.call("windows", pid, requests)) as Array<Record<string, unknown>>;
  }

  async connect(pid: number, credential?: string): Promise<PluginChannelsLike> {
    const r = (await this.call("connect", pid, credential)) as { c: number; credential: string; instance: string };
    const conn: Conn = { changed: new Set(), lost: new Set() };
    this.conns.set(r.c, conn);
    // A connection of a helper that has since died must not reach the next helper's connections.
    const child = this.child;
    const call = (m: string, ...a: unknown[]) => (this.child === child ? this.call(m, r.c, ...a) : Promise.reject(new Error(HELPER_GONE)));
    return {
      credential: r.credential,
      instance: r.instance,
      discover: async () => (await call("discover")) as Array<{ endpoint: string; name: string }>,
      open: async (endpoint, key) => (await call("open", endpoint, key)) as string,
      send: async (channel, seq, data) => (await call("send", channel, seq, data)) as { seq: number; cursor: number },
      read: async (channel, cursor) => (await call("read", channel, cursor)) as { cursor: number; status: string; data?: string },
      close: async (channel) => void (await call("close", channel)),
      disconnect: () => {
        this.conns.delete(r.c);
        call("disconnect").catch(() => {});
      },
      onChanged: (fn) => {
        conn.changed.add(fn);
        return () => void conn.changed.delete(fn);
      },
      onLost: (fn) => {
        conn.lost.add(fn);
        return () => void conn.lost.delete(fn);
      },
    };
  }
}
