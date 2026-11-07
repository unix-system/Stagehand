// Stagehand-level framing for messages that exceed what one channel send should carry
// (docs/protocol.md "Native transport"): ordered chunks with a transfer id and a content hash.
import { createHash } from "node:crypto";

/** The channel accepts 1 MiB per send; JSON escaping can expand chunk text, so stay far below. */
export const INLINE_LIMIT_BYTES = 512 * 1024;
export const CHUNK_BYTES = 128 * 1024;
const MAX_TRANSFERS = 16;
const MAX_TRANSFER_BYTES = 256 * 1024 * 1024;

export interface ChunkMessage {
  t: "chunk";
  x: string;
  i: number;
  n: number;
  h: string;
  d: string;
}

export const sha1Hex = (s: string): string => createHash("sha1").update(s, "utf8").digest("hex");

/** Split `text` into UTF-8 safe pieces of at most `bytes` bytes. */
export function splitUtf8(text: string, bytes: number): string[] {
  const buf = Buffer.from(text, "utf8");
  const out: string[] = [];
  let at = 0;
  while (at < buf.length) {
    let end = Math.min(at + bytes, buf.length);
    // never cut inside a multi-byte sequence (continuation bytes are 10xxxxxx)
    while (end < buf.length && end > at && (buf[end]! & 0xc0) === 0x80) end--;
    out.push(buf.subarray(at, end).toString("utf8"));
    at = end;
  }
  return out;
}

/** Encode one logical message: a single string when small, else an ordered list of chunk messages. */
export function frameMessage(json: string, transferId: string): string[] {
  if (Buffer.byteLength(json, "utf8") <= INLINE_LIMIT_BYTES) return [json];
  const h = sha1Hex(json);
  const parts = splitUtf8(json, CHUNK_BYTES);
  return parts.map((d, i) => JSON.stringify({ t: "chunk", x: transferId, i, n: parts.length, h, d } satisfies ChunkMessage));
}

export class FramingError extends Error {}

/** Reassembles chunk messages; `accept` returns the logical JSON text once the last chunk arrived and verified. */
export class Reassembler {
  private readonly transfers = new Map<string, { n: number; h: string; parts: string[]; bytes: number }>();

  accept(msg: ChunkMessage): string | null {
    let t = this.transfers.get(msg.x);
    if (!t) {
      if (msg.i !== 0) throw new FramingError(`chunk ${msg.i} of unknown transfer ${msg.x}`);
      if (this.transfers.size >= MAX_TRANSFERS) throw new FramingError("too many concurrent transfers");
      t = { n: msg.n, h: msg.h, parts: [], bytes: 0 };
      this.transfers.set(msg.x, t);
    }
    if (msg.i !== t.parts.length || msg.n !== t.n || msg.h !== t.h) {
      this.transfers.delete(msg.x);
      throw new FramingError(`transfer ${msg.x}: out-of-order or inconsistent chunk ${msg.i}/${msg.n}`);
    }
    t.parts.push(msg.d);
    t.bytes += Buffer.byteLength(msg.d, "utf8");
    if (t.bytes > MAX_TRANSFER_BYTES) {
      this.transfers.delete(msg.x);
      throw new FramingError(`transfer ${msg.x} exceeds ${MAX_TRANSFER_BYTES} bytes`);
    }
    if (t.parts.length < t.n) return null;
    this.transfers.delete(msg.x);
    const full = t.parts.join("");
    if (sha1Hex(full) !== t.h) throw new FramingError(`transfer ${msg.x}: content hash mismatch`);
    return full;
  }

  pending(): number {
    return this.transfers.size;
  }
}
