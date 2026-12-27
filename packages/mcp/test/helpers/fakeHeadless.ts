// A headless Studio behind Studio's MCP server: runs the few Luau calls the daemon makes, with a scripted plugin
// node in place of the injected one. It keeps the same numbering rules as plugin/src/Transport/Mailbox.luau.
import type { DataModel, HeadlessStudio, StudioMcp } from "../../src/broker/studiomcp/client.js";

type Msg = Record<string, any>;

class Node {
  private out: Array<[number, Msg]> = [];
  private seq = 0;
  private accepted = 0;
  private wake: () => void = () => {};
  nodeId: string | null = null;
  closed = false;
  readonly commands: Msg[] = [];

  constructor(
    readonly on: DataModel,
    readonly args: Msg,
    readonly studio: FakeHeadless,
  ) {
    this.send({
      t: "req",
      rid: "1",
      method: "POST",
      path: "/attach",
      body: {
        protocolVersion: 1,
        role: args.role,
        placeId: 0,
        placeName: "Game",
        pluginVersion: "t",
        transport: "studiomcp",
        sessionId: args.sessionId ?? null,
        instanceId: `${on}-${Math.random()}`,
        ...(args.role === "client" ? { playerName: "Player1", userId: -1 } : {}),
      },
    });
  }

  send(msg: Msg): void {
    this.out.push([++this.seq, msg]);
    this.wake();
  }

  events(events: Msg[]): void {
    this.send({ t: "req", ack: "commit", method: "POST", path: "/events", body: { node: this.nodeId, events } });
  }

  async poll(ack: number, waitS: number): Promise<string> {
    this.out = this.out.filter(([s]) => s > ack);
    if (!this.out.length) {
      await new Promise<void>((resolve, reject) => {
        const t = setTimeout(resolve, waitS * 1000);
        this.wake = () => {
          clearTimeout(t);
          if (this.closed) reject(new Error("Target is closed (test ended)"));
          else resolve();
        };
      });
    }
    return JSON.stringify({ in: this.accepted, m: this.out });
  }

  deliver(from: number, messages: Msg[]): number {
    messages.forEach((m, i) => {
      if (from + i !== this.accepted + 1) return;
      this.accepted++;
      queueMicrotask(() => this.receive(m));
    });
    return this.accepted;
  }

  private receive(m: Msg): void {
    if (m.t === "res") {
      if (!m.data?.nodeId) return;
      this.nodeId = m.data.nodeId;
      this.events([{ seq: 1, type: "node.ready", t: 0, catalogHash: "h" }]);
      if (this.on === "Server") this.events([{ seq: 2, type: "session.ready", t: 0, sessionId: this.args.sessionId, players: this.studio.players }]);
      return;
    }
    const c = m.command;
    this.commands.push(c);
    let result: unknown = {};
    if (c.type === "catalog") result = { entries: [] };
    if (c.type === "run_segment") {
      const steps = c.params.steps.map((s: Msg) => ({ id: s.id, status: "passed", durationMs: 1 }));
      result = { segmentId: c.params.segmentId, status: "passed", steps, vars: {} };
    }
    this.send({ t: "req", ack: "commit", method: "POST", path: "/result", body: { node: this.nodeId, commandId: c.id, ok: true, result } });
  }

  close(): void {
    this.closed = true;
    this.wake();
  }
}

export class FakeHeadless implements StudioMcp {
  readonly nodes = new Map<DataModel, Node>();
  readonly plays: boolean[] = [];
  mode = "Edit";
  kicked = false;
  closed = false;
  /** Fail this many calls in a way that may or may not have reached Studio. */
  flaky = 0;
  /** Refuse this many starts the way Studio does right after a stop. */
  stopping = 0;
  /** After a stop, still report Play this often, as Studio does. */
  lagging = 0;
  readonly list: HeadlessStudio[] = [{ id: "s1", name: "Game", file: "demo.rbxl", placeId: 0, mode: "Edit" }];

  get players(): Msg[] {
    return this.kicked ? [] : [{ name: "Player1", userId: -1 }];
  }

  async studios(): Promise<HeadlessStudio[]> {
    const mode = this.mode === "Edit" && this.lagging-- > 0 ? "Play" : this.mode;
    return this.list.map((s) => (s.id === "s1" ? { ...s, mode } : s));
  }

  async play(_id: string, start: boolean): Promise<void> {
    if (start && this.stopping-- > 0) throw new Error("Stop play hasn't finished yet");
    this.plays.push(start);
    this.mode = start ? "Play" : "Edit";
    this.kicked = false;
    if (start) return;
    for (const on of ["Server", "Client"] as const) {
      this.nodes.get(on)?.close();
      this.nodes.delete(on);
    }
  }

  async execute(_id: string, on: DataModel, code: string): Promise<string> {
    if (on !== "Edit" && this.mode === "Edit") throw new Error("Target is closed (no test is running)");
    const start = /\.start\(.*JSONDecode\(\[(=*)\[\n([\s\S]*?)\]\1\]/.exec(code);
    if (start) {
      this.nodes.set(on, new Node(on, JSON.parse(start[2]!), this));
      return "started";
    }
    if (code.includes(":Kick(")) return (this.kicked = true), "";
    const node = this.nodes.get(on);
    if (code.includes("box:stop()")) return node?.close(), this.nodes.delete(on), "";
    if (!node) throw new Error("attempt to index nil with 'poll'");
    const poll = /:poll\((\d+), (\d+)\)/.exec(code);
    if (poll) return node.poll(Number(poll[1]), Number(poll[2]));
    const deliver = /:deliver\((\d+), \[(=*)\[\n([\s\S]*)\]\2\]\)$/.exec(code);
    if (!deliver) throw new Error(`unexpected code: ${code.slice(0, 200)}`);
    const n = node.deliver(Number(deliver[1]), JSON.parse(deliver[3]!));
    if (this.flaky-- > 0) throw new Error("the request timed out"); // it was accepted, but the answer got lost
    return String(n);
  }

  async close(): Promise<void> {
    this.closed = true;
  }
}
