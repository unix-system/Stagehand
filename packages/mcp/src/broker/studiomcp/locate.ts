// Finds Roblox's own Studio MCP server (StudioMCP), which ships with Studio.
import { execFile } from "node:child_process";
import { existsSync, readdirSync, statSync } from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { isWsl, toWslPath } from "../native/sdk.js";

const run = promisify(execFile);

/** Folders that hold one folder per installed Studio version. */
async function versionFolders(env: NodeJS.ProcessEnv): Promise<string[]> {
  let roaming = env.APPDATA;
  let local = env.LOCALAPPDATA;
  if (isWsl()) {
    try {
      const { stdout } = await run("/mnt/c/Windows/System32/cmd.exe", ["/d", "/c", "echo %APPDATA%&echo %LOCALAPPDATA%"], { timeout: 5_000, cwd: "/mnt/c" });
      [roaming, local] = await Promise.all(stdout.split(/\r?\n/).slice(0, 2).map((l) => toWslPath(l.trim())));
    } catch {
      return [];
    }
  }
  return [
    ...(roaming ? [path.join(roaming, "com.revolution.rml-launcher/studio/versions")] : []),
    ...(local ? [path.join(local, "Roblox/Versions")] : []),
  ];
}

/** Path of the newest StudioMCP, or null. `STAGEHAND_STUDIO_MCP` overrides the search. */
export async function findStudioMcp(env: NodeJS.ProcessEnv = process.env): Promise<string | null> {
  const given = env.STAGEHAND_STUDIO_MCP;
  if (given) return isWsl() ? toWslPath(given).catch(() => given) : given;
  if (process.platform === "darwin") {
    const mac = "/Applications/RobloxStudio.app/Contents/MacOS/StudioMCP";
    return existsSync(mac) ? mac : null;
  }
  const found: Array<{ file: string; time: number }> = [];
  for (const folder of await versionFolders(env)) {
    let versions: string[] = [];
    try {
      versions = readdirSync(folder);
    } catch {
      continue; // this kind of installation is not present
    }
    for (const v of versions) {
      const file = path.join(folder, v, "StudioMCP.exe");
      if (existsSync(file)) found.push({ file, time: statSync(file).mtimeMs });
    }
  }
  return found.sort((a, b) => b.time - a.time)[0]?.file ?? null;
}
