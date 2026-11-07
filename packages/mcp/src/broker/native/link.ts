// One ordered, durable duplex message stream over a native plugin channel handle.
//
// Outbound: a single in-flight send per handle. The sequence number is allocated once when a message starts
// sending and its exact bytes are retained until the receipt arrives; a pipe loss or timeout retries those
// same bytes (an identical retry of the latest committed sequence returns the original receipt, so the plugin
// never sees a message twice). Higher-priority messages (results, cancellation, replies) go first, but never
// pre-empt a send already in flight.
// Inbound: drained from a byte cursor that is checkpointed only after the message was applied.
import { frameMessage, FramingError, Reassembler } from "./framing.js";

export interface ChannelApi {
  send(channel: string, seq: number, data: string): Promise<{ seq: number; cursor: number }>;
  read(channel: string, cursor: number): Promise<{ cursor: number; status: string; data?: string }>;
  close(channel: string): Promise<void>;
}

export type Priority = 0 | 1;

export interface LinkOptions {
  handle: string;
  api: ChannelApi | null;
  /** Called for every complete logical message, in order, exactly once per cursor position. */
  onMessage: (msg: Record<string, unknown>) => void;
  /** The channel can no longer carry messages (closed generation, conflicting sequence, retries exhausted). */
  onFatal: (reason: string) => void;
  log?: (m: string) => void;
  retryBaseMs?: number;
  maxAttempts?: number;
}

export interface LinkSnapshot {
  handle: string;
  sent: number; // last committed outbound sequence
  cursor: number; // inbound byte cursor
  backlog: number; // queued + in-flight outbound messages
  inflight: number | null;
  suspended: boolean;
  closed: boolean;
  lastError: string | null;
}

const PIPE_LOSS = /disconnect|unavailable|pipe|lost|reconnect/i;
const FATAL = /conflict|closed|wrong resume credential|unknown channel|no such channel|generation/i;

export class Link {
  readonly handle: string;
  private api: ChannelApi | null;
  private seq = 0;
  private cursor = 0;
  private inflight: { seq: number; data: string } | null = null;
  private readonly queues: [string[], string[]] = [[], []];
  private sending = false;
  private draining = false;
  private again = false;
  private attempts = 0;
  private closed = false;
  private lastError: string | null = null;
  private transfer = 0;
  private readonly reassembler = new Reassembler();
  private timer: NodeJS.Timeout | null = null;
  private readonly retryBaseMs: number;
  private readonly maxAttempts: number;

  constructor(private readonly opts: LinkOptions) {
    this.handle = opts.handle;
    this.api = opts.api;
    this.retryBaseMs = opts.retryBaseMs ?? 200;
    this.maxAttempts = opts.maxAttempts ?? 20;
  }

  snapshot(): LinkSnapshot {
    return {
      handle: this.handle,
      sent: this.seq,
      cursor: this.cursor,
      backlog: this.queues[0].length + this.queues[1].length + (this.inflight ? 1 : 0),
      inflight: this.inflight?.seq ?? null,
      suspended: this.api === null,
      closed: this.closed,
      lastError: this.lastError,
    };
  }

  get isClosed(): boolean {
    return this.closed;
  }

  /** Queue one logical message (framed into chunks when large). */
  enqueue(msg: Record<string, unknown>, priority: Priority = 1): void {
    if (this.closed) throw new Error(`channel ${this.handle} is closed`);
    const frames = frameMessage(JSON.stringify(msg), `${this.handle.slice(-8)}-${++this.transfer}`);
    this.queues[priority].push(...frames);
    void this.pumpSend();
  }

  /** The pipe dropped: stop calling it, keep every queued and in-flight byte for the reconnect. */
  suspend(): void {
    this.api = null;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
  }

  /** A (re)connected pipe: retry the in-flight message with the same bytes, then catch up on inbound. */
  resume(api: ChannelApi): void {
    this.api = api;
    this.attempts = 0;
    void this.pumpSend();
    this.wake();
  }

  /** Channel-changed notification (or a poll): drain inbound messages. */
  wake(): void {
    if (this.closed) return;
    if (this.draining) {
      this.again = true;
      return;
    }
    void this.drain();
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    if (this.timer) clearTimeout(this.timer);
    const api = this.api;
    this.api = null;
    try {
      await api?.close(this.handle);
    } catch {
      /* the plugin may already be gone */
    }
  }

  private fatal(reason: string): void {
    if (this.closed) return;
    this.closed = true;
    this.lastError = reason;
    if (this.timer) clearTimeout(this.timer);
    this.opts.onFatal(reason);
  }

  private retryLater(ms: number, fn: () => void): void {
    if (this.timer || this.closed) return;
    this.timer = setTimeout(() => {
      this.timer = null;
      fn();
    }, ms);
    this.timer.unref();
  }

  private async pumpSend(): Promise<void> {
    if (this.sending) return;
    this.sending = true;
    try {
      while (!this.closed) {
        const api = this.api;
        if (!api) return; // suspended: resume() restarts the pump
        if (!this.inflight) {
          const data = this.queues[0].shift() ?? this.queues[1].shift();
          if (data === undefined) return;
          this.inflight = { seq: this.seq + 1, data };
        }
        const cur = this.inflight;
        try {
          const receipt = await api.send(this.handle, cur.seq, cur.data);
          if (Number(receipt.seq) !== cur.seq) throw new Error(`receipt for sequence ${receipt.seq}, expected ${cur.seq} (conflict)`);
          this.seq = cur.seq;
          this.inflight = null;
          this.attempts = 0;
          this.lastError = null;
        } catch (e) {
          const msg = (e as Error).message ?? String(e);
          this.lastError = msg;
          if (this.api !== api) continue; // suspended (loop top returns) or resumed on a new pipe (retry now)
          if (PIPE_LOSS.test(msg)) {
            this.api = null; // wait for resume(); the bytes stay in `inflight`
            return;
          }
          if (FATAL.test(msg)) return this.fatal(`send ${cur.seq}: ${msg}`);
          if (++this.attempts > this.maxAttempts) return this.fatal(`send ${cur.seq} failed ${this.attempts} times: ${msg}`);
          // delivery is uncertain (timeout): retry the exact bytes after a pause before advancing
          this.retryLater(Math.min(this.retryBaseMs * 2 ** (this.attempts - 1), 5_000), () => void this.pumpSend());
          return;
        }
      }
    } finally {
      this.sending = false;
    }
  }

  private async drain(): Promise<void> {
    this.draining = true;
    try {
      do {
        this.again = false;
        for (;;) {
          const api = this.api;
          if (!api || this.closed) return;
          let page;
          try {
            page = await api.read(this.handle, this.cursor);
          } catch (e) {
            const msg = (e as Error).message ?? String(e);
            this.lastError = msg;
            if (this.api !== api || PIPE_LOSS.test(msg)) {
              if (this.api === api) this.api = null;
              return;
            }
            if (FATAL.test(msg)) return this.fatal(`read: ${msg}`);
            this.retryLater(500, () => this.wake());
            return;
          }
          if (page.data === undefined) {
            if (page.status === "completed" || /closed|failed|interrupted/i.test(page.status)) return this.fatal(`channel ${page.status}`);
            break;
          }
          this.apply(page.data);
          this.cursor = page.cursor; // checkpoint only after the message was applied
        }
      } while (this.again);
    } finally {
      this.draining = false;
    }
  }

  private apply(text: string): void {
    try {
      let msg = JSON.parse(text) as Record<string, unknown>;
      if (msg.t === "chunk") {
        const full = this.reassembler.accept(msg as never);
        if (full === null) return;
        msg = JSON.parse(full) as Record<string, unknown>;
      }
      this.opts.onMessage(msg);
    } catch (e) {
      // A poison message must not wedge the stream: log it and move on.
      this.opts.log?.(`channel ${this.handle}: dropped an undecodable message (${e instanceof FramingError ? e.message : String(e)})`);
    }
  }
}
