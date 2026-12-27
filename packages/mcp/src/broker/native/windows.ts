// The slice of the roblox-assistant bridge that lists and arranges Studio's own windows and panels, plus the
// adapter that turns the SDK modules into the interface the daemon uses.
import type { ChannelSdk, PluginChannelsLike } from "./bridge.js";

export interface Bounds {
  x: number;
  y: number;
  width: number;
  height: number;
}

/** One Studio window or dock panel, as `native_windows` reports it (extra fields are ignored). */
export interface StudioWindow {
  windowId: string;
  kind: string;
  label: string;
  visible: boolean;
  selected?: boolean;
  floating?: boolean;
  bounds?: Bounds;
  /** Window ids of the panels sharing its tab strip. */
  tabGroup?: string[];
  objectName?: string;
}

export interface SdkModule {
  listInstances?: ChannelSdk["listInstances"];
  PluginChannels?: { connect(pid: number, credential?: string): Promise<PluginChannelsLike> };
}

interface Wire {
  request(op: string, params?: Record<string, unknown>): Promise<Record<string, unknown>>;
  close(): void;
}

interface WireModule {
  PipeWire: { open(pid: number): Promise<Wire> };
}

interface ResultsModule {
  /** Reads an answer that was too large to be sent inline. */
  resolveResponse(wire: Wire, result: Record<string, unknown>): Promise<Record<string, unknown>>;
}

/** Imports another module of the bridge by its file name. */
export type LoadModule = (file: string) => Promise<unknown>;

/**
 * Run `native_windows` requests on a short-lived connection. Studio accepts only a few agent connections, so
 * none is kept for something this rare.
 */
export async function windowRequests(load: LoadModule, pid: number, requests: Array<Record<string, unknown>>): Promise<Array<Record<string, unknown>>> {
  const { PipeWire } = (await load("wire.js")) as WireModule;
  const { resolveResponse } = (await load("operation-results.js")) as ResultsModule;
  const conn = await PipeWire.open(pid);
  try {
    const target = await conn.request("native_target");
    if (target.windowControlVersion !== 1) throw new Error("this Studio build has no window control");
    const out: Array<Record<string, unknown>> = [];
    for (const r of requests) out.push(await resolveResponse(conn, await conn.request("native_windows", r)));
    return out;
  } finally {
    conn.close();
  }
}

export function adaptSdk(mod: SdkModule, load: LoadModule): ChannelSdk {
  return {
    listInstances: () => mod.listInstances!(),
    connect: (pid, credential) => mod.PluginChannels!.connect(pid, credential),
    windows: (pid, requests) => windowRequests(load, pid, requests),
  };
}
