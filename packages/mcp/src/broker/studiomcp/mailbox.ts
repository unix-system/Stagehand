// The daemon's half of plugin/src/Transport/Mailbox.luau: an ordered message stream to one injected node, made of
// `execute` calls. One call waits in Studio for outbound messages, others deliver commands meanwhile. Both sides
// number their messages and repeat what was not acknowledged, so a failed call loses and repeats nothing.
import { type ChunkMessage, Reassembler } from "../native/framing.js";

export interface MailboxOptions {
  /** `_G` key of the node's mailbox (plain ASCII). */
  key: string;
  execute: (code: string, timeoutMs: number) => Promise<string>;
  onMessage: (msg: Record<string, unknown>) => void;
  /** The node can no longer be reached: its DataModel closed, or calls keep failing. */
  onLost: (reason: string) => void;
}

const POLL_WAIT_S = 15;
const CALL_SLACK_MS = 15_000;
const MAX_FAILURES = 3;
const RETRY_MS = 250;
const MAX_BATCH = 100;
/** Studio's wording when the DataModel, its Studio or the mailbox in it is gone. */
const GONE = /target is closed|not available|attempt to index nil|studio.*(not found|closed|disconnected)|not connected|connection closed/i;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

/** A Luau literal for any text without NUL or carriage returns, such as JSON. */
export function luauString(text: string): string {
  let level = 0;
  while (text.includes(`]${"=".repeat(level)}]`) || text.endsWith(`]${"=".repeat(level)}`)) level++;
  const eq = "=".repeat(level);
  return `[${eq}[\n${text}]${eq}]`;
}

export class Mailbox {
  private readonly queue: Array<Record<string, unknown>> = [];
  /** Number of the first queued message. */
  private first = 1;
  private ack = 0;
  private sending = false;
  private closed = false;
  private readonly reassembler = new Reassembler();

  constructor(private readonly opts: MailboxOptions) {}

  get isClosed(): boolean {
    return this.closed;
  }

  start(): void {
    void this.receive();
  }

  send(msg: Record<string, unknown>): void {
    if (this.closed) throw new Error("the node's mailbox is closed");
    this.queue.push(msg);
    void this.flush();
  }

  /** Stop using the mailbox. The node itself is stopped by whoever closes its DataModel, or by `_G[key]:stop()`. */
  close(): void {
    this.closed = true;
  }

  private lose(reason: string): void {
    if (this.closed) return;
    this.closed = true;
    this.opts.onLost(reason);
  }

  /** Run `code` until it succeeds; null once the node is lost. */
  private async insist(code: string, timeoutMs: number): Promise<string | null> {
    for (let failures = 1; !this.closed; failures++) {
      try {
        return await this.opts.execute(code, timeoutMs);
      } catch (e) {
        const why = (e as Error).message;
        if (GONE.test(why) || failures >= MAX_FAILURES) this.lose(why);
        else await sleep(RETRY_MS);
      }
    }
    return null;
  }

  private async flush(): Promise<void> {
    if (this.sending) return;
    this.sending = true;
    try {
      while (this.queue.length && !this.closed) {
        const batch = JSON.stringify(this.queue.slice(0, MAX_BATCH));
        const r = await this.insist(`return _G[${JSON.stringify(this.opts.key)}]:deliver(${this.first}, ${luauString(batch)})`, CALL_SLACK_MS);
        if (r === null) return;
        const accepted = Number(r) - this.first + 1;
        if (!(accepted > 0)) return this.lose(`the node accepted no message (answered ${r.slice(0, 80)})`);
        this.queue.splice(0, accepted);
        this.first += accepted;
      }
    } finally {
      this.sending = false;
    }
  }

  private async receive(): Promise<void> {
    while (!this.closed) {
      const text = await this.insist(`return _G[${JSON.stringify(this.opts.key)}]:poll(${this.ack}, ${POLL_WAIT_S})`, POLL_WAIT_S * 1000 + CALL_SLACK_MS);
      if (text === null || this.closed) return;
      try {
        for (const [seq, msg] of (JSON.parse(text) as { m: Array<[number, Record<string, unknown>]> }).m) {
          if (seq <= this.ack) continue;
          this.ack = seq;
          const whole = msg.t === "chunk" ? this.reassembler.accept(msg as unknown as ChunkMessage) : null;
          if (msg.t !== "chunk") this.opts.onMessage(msg);
          else if (whole !== null) this.opts.onMessage(JSON.parse(whole) as Record<string, unknown>);
        }
      } catch (e) {
        return this.lose(`unreadable answer from the node: ${(e as Error).message}`);
      }
    }
  }
}
