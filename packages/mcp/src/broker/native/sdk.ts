// Finds the roblox-assistant channel SDK and says honestly whether this machine can use it.
//
// The SDK talks to Studio over Windows named pipes. A daemon running on Windows loads it in-process. A daemon
// running under WSL cannot open those pipes itself, so it starts a small helper with the Windows Node.js and
// proxies the same interface over the helper's stdin and stdout (helper.ts, remote.ts).
import { execFile } from "node:child_process";
import { existsSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { promisify } from "node:util";
import type { ChannelSdk } from "./bridge.js";
import { HelperSdk } from "./remote.js";
import { adaptSdk, type SdkModule } from "./windows.js";

const run = promisify(execFile);

export interface LoadedSdk {
  sdk: ChannelSdk | null;
  error: string | null;
  /** How the pipes are reached: `direct` on Windows, `wsl-helper` from WSL. */
  via?: "direct" | "wsl-helper";
}

const SDK_FILE = "roblox-assistant/assistant_bridge/dist/src/plugin-channels.js";

export function isWsl(platform: string = process.platform, release: string = os.release()): boolean {
  return platform === "linux" && /microsoft/i.test(release);
}

/** Every directory from `from` up to the filesystem root. */
export function ancestors(from: string): string[] {
  const out: string[] = [];
  for (let dir = path.resolve(from); ; dir = path.dirname(dir)) {
    out.push(dir);
    if (path.dirname(dir) === dir) return out;
  }
}

/** `RML_BRIDGE_SDK`, or a roblox-assistant checkout next to any directory above this file. */
export function findSdkFile(env: NodeJS.ProcessEnv = process.env, from = path.dirname(fileURLToPath(import.meta.url))): string | null {
  if (env.RML_BRIDGE_SDK) return env.RML_BRIDGE_SDK;
  return ancestors(from).map((d) => path.join(d, SDK_FILE)).find((f) => existsSync(f)) ?? null;
}

const MISSING = `the roblox-assistant channel SDK was not found; build ../roblox-assistant/assistant_bridge or set RML_BRIDGE_SDK to its dist/src/plugin-channels.js`;

/** Locate the channel SDK for this platform. Never throws: `error` says why native is unavailable. */
export async function loadChannelSdk(log?: (m: string) => void): Promise<LoadedSdk> {
  if (process.platform === "win32") return loadDirect();
  if (isWsl()) return loadThroughHelper(log);
  return { sdk: null, error: `the native transport needs Studio on Windows (this daemon runs on ${process.platform})` };
}

async function loadDirect(): Promise<LoadedSdk> {
  let last = "";
  const file = findSdkFile();
  const attempts: string[] = ["rml-assistant-bridge/plugin-channels", ...(file ? [pathToFileURL(file).href] : [])];
  for (const target of attempts) {
    try {
      const mod = (await import(target)) as SdkModule;
      if (!mod.listInstances || !mod.PluginChannels) continue;
      const load = (f: string) => (file ? import(pathToFileURL(path.join(path.dirname(file), f)).href) : Promise.reject(new Error("window control needs a roblox-assistant checkout")));
      return { sdk: adaptSdk(mod, load), error: null, via: "direct" };
    } catch (e) {
      last = (e as Error).message;
    }
  }
  return { sdk: null, error: last && file ? `the roblox-assistant channel SDK at ${file} did not load: ${last}` : MISSING };
}

async function loadThroughHelper(log?: (m: string) => void): Promise<LoadedSdk> {
  const file = findSdkFile();
  if (!file) return { sdk: null, error: MISSING };
  const script = helperScript();
  if (!script) return { sdk: null, error: "the Windows helper script is missing; rebuild stagehand-mcp (pnpm --filter stagehand-mcp build)" };
  const node = await findWindowsNode();
  if (!node) return { sdk: null, error: "running under WSL and no Windows Node.js was found to open Studio's pipes; install Node.js on Windows or set STAGEHAND_WINDOWS_NODE to node.exe" };
  const sdk = new HelperSdk({ node, script: await toWindowsPath(script), sdkFile: await toWindowsPath(file), log });
  try {
    await sdk.start();
    return { sdk, error: null, via: "wsl-helper" };
  } catch (e) {
    sdk.dispose();
    return { sdk: null, error: `the Windows helper (${node}) did not start: ${(e as Error).message}` };
  }
}

/** The built helper: next to the bundle, or in dist when running from source. */
function helperScript(): string | null {
  const here = path.dirname(fileURLToPath(import.meta.url));
  return ancestors(here).slice(0, 5).flatMap((d) => [path.join(d, "native-helper.mjs"), path.join(d, "dist/native-helper.mjs")]).find((f) => existsSync(f)) ?? null;
}

export async function toWindowsPath(p: string): Promise<string> {
  if (/^[a-zA-Z]:[\\/]/.test(p) || p.startsWith("\\\\")) return p;
  const { stdout } = await run("wslpath", ["-w", p], { timeout: 5_000 });
  return stdout.trim();
}

export async function toWslPath(p: string): Promise<string> {
  if (p.startsWith("/")) return p;
  const { stdout } = await run("wslpath", ["-u", p], { timeout: 5_000 });
  return stdout.trim();
}

/** A Windows node.exe usable from WSL, as a Linux path. */
export async function findWindowsNode(env: NodeJS.ProcessEnv = process.env): Promise<string | null> {
  if (env.STAGEHAND_WINDOWS_NODE) return toWslPath(env.STAGEHAND_WINDOWS_NODE).catch(() => env.STAGEHAND_WINDOWS_NODE!);
  for (const dir of (env.PATH ?? "").split(":")) {
    if (dir.startsWith("/mnt/") && existsSync(path.join(dir, "node.exe"))) return path.join(dir, "node.exe");
  }
  // A PATH without the Windows entries (interop.appendWindowsPath=false, or a client that trims it).
  const cmd = "/mnt/c/Windows/System32/cmd.exe";
  if (existsSync(cmd)) {
    try {
      const { stdout } = await run(cmd, ["/d", "/c", "where", "node"], { timeout: 5_000, cwd: "/mnt/c" });
      const first = stdout.split(/\r?\n/).map((l) => l.trim()).find((l) => /node\.exe$/i.test(l));
      if (first) return await toWslPath(first);
    } catch {
      /* not on the Windows PATH either */
    }
  }
  const standard = "/mnt/c/Program Files/nodejs/node.exe";
  return existsSync(standard) ? standard : null;
}
