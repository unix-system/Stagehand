// The few calls Stagehand makes to Roblox's Studio MCP server. It is the only way to run code in a headless
// Studio: that loads no user plugins, and blocks localhost HTTP.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import { isWsl } from "../native/sdk.js";
import { findStudioMcp } from "./locate.js";

export interface HeadlessStudio {
  id: string;
  name: string;
  /** File name of a local place. */
  file: string | null;
  placeId: number;
  /** `Edit`, or what the Studio is doing instead (`Play`, …). */
  mode: string;
}

export type DataModel = "Edit" | "Server" | "Client";

export interface StudioMcp {
  /** Headless Studios that have a place open. */
  studios(): Promise<HeadlessStudio[]>;
  /** Run Luau and return what it returned as text; rejects with Studio's message. */
  execute(studio: string, on: DataModel, code: string, timeoutMs: number): Promise<string>;
  /** Start or stop a Play test. */
  play(studio: string, start: boolean): Promise<void>;
  close(): Promise<void>;
}

interface ListedStudio {
  id: string;
  name?: string;
  file?: string;
  placeId?: number;
  mode?: string;
  headless?: boolean;
}

const PLAY_TIMEOUT_MS = 90_000;
/** The list is empty for a moment after connecting, while the open Studios register. */
const LIST_SETTLE_MS = 2_000;

export async function connectStudioMcp(onClose: () => void): Promise<StudioMcp> {
  const command = await findStudioMcp();
  if (!command) throw new Error("Studio's MCP server (StudioMCP) was not found; set STAGEHAND_STUDIO_MCP to its path");
  const client = new Client({ name: "stagehand", version: "0.1.0" });
  await client.connect(new StdioClientTransport({ command, args: ["--stdio"], stderr: "ignore", ...(isWsl() ? { cwd: "/mnt/c" } : {}) }));
  client.onclose = onClose;
  const connectedAt = Date.now();

  const call = async (name: string, args: Record<string, unknown>, timeout: number): Promise<string> => {
    const r = await client.callTool({ name, arguments: args }, undefined, { timeout });
    const text = (r.content as Array<{ type: string; text?: string }>).map((c) => c.text ?? "").join("");
    if (r.isError) throw new Error(text || `${name} failed`);
    return text;
  };
  const list = async (): Promise<ListedStudio[]> => (JSON.parse(await call("list_roblox_studios", {}, 15_000)) as { studios?: ListedStudio[] }).studios ?? [];

  return {
    async studios() {
      let all = await list();
      while (!all.length && Date.now() - connectedAt < LIST_SETTLE_MS) {
        await new Promise((r) => setTimeout(r, 200));
        all = await list();
      }
      return all
        .filter((s) => s.headless && (s.file || s.placeId)) // a headless Studio itself is listed too, without a place
        .map((s) => ({ id: s.id, name: s.name ?? "", file: s.file ?? null, placeId: s.placeId ?? 0, mode: s.mode ?? "Edit" }));
    },
    execute: (studio, on, code, timeoutMs) => call("execute_luau", { studio_id: studio, datamodel_type: on, code }, timeoutMs),
    play: async (studio, start) => void (await call("start_stop_play", { studio_id: studio, is_start: start }, PLAY_TIMEOUT_MS)),
    close: () => client.close(),
  };
}
