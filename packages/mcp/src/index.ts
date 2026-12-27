#!/usr/bin/env node
// stagehand-mcp: HTTP broker for Studio nodes + MCP server over stdio.
import { parseArgs } from "node:util";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { DEFAULT_PORT, PORT_RANGE } from "./broker/protocol.js";
import { Daemon } from "./daemon.js";
import { parseDuration } from "./spec/values.js";
import { createMcpServer } from "./server/index.js";

const HELP = `stagehand-mcp [options]

  --root <dir>          project dir (tests in <root>/playtests, runs in <root>/.stagehand/runs; default cwd)
  --port <n>            start of the broker port range (default $STAGEHAND_PORT or ${DEFAULT_PORT}); the first free of n..n+${PORT_RANGE - 1} is used
  --place <id|name>     Studio to drive when several are open: placeId or a substring of the place name (default $STAGEHAND_PLACE)
  --transport <mode>    native | http | auto (default $STAGEHAND_TRANSPORT or auto): native = Studio plugin channel only,
                        no HTTP broker; http = HTTP broker only; auto = both (the plugin picks one route per attachment)
  --idle-timeout <dur>  end idle Studio sessions after this long (default 120s; 0 = never)
  --launch-timeout <dur> how long Studio may take to start a test (default 90s; big places need more)
  --release-after <dur> give up the port and the Studio connections after this long without use (default 10m; 0 = never);
                        the next tool that needs Studio opens them again
  --broker-only         run only the HTTP broker (no MCP stdio), for debugging
  -h, --help
`;

function numOrDur(v: string): string | number {
  return /^\d+(\.\d+)?$/.test(v) ? Number(v) : v;
}

async function main(): Promise<void> {
  const { values } = parseArgs({
    options: {
      root: { type: "string" },
      port: { type: "string" },
      place: { type: "string" },
      transport: { type: "string" },
      "allow-eval": { type: "boolean", default: false }, // removed with eval_lua; accepted and ignored so old configs still start
      "idle-timeout": { type: "string" },
      "launch-timeout": { type: "string" },
      "release-after": { type: "string" },
      "broker-only": { type: "boolean", default: false },
      help: { type: "boolean", short: "h", default: false },
    },
    allowPositionals: false,
  });
  if (values.help) {
    process.stderr.write(HELP);
    return;
  }
  const port = Number(values.port ?? process.env.STAGEHAND_PORT ?? DEFAULT_PORT);
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error(`invalid port ${values.port}`);
  const transport = String(values.transport ?? process.env.STAGEHAND_TRANSPORT ?? "auto");
  if (transport !== "native" && transport !== "http" && transport !== "auto") throw new Error(`invalid --transport ${transport} (native | http | auto)`);
  const dur = (key: "idle-timeout" | "launch-timeout" | "release-after"): number | undefined =>
    values[key] === undefined ? undefined : parseDuration(numOrDur(values[key]));
  const daemon = new Daemon({
    root: values.root ?? process.cwd(),
    port,
    transport,
    lazy: !values["broker-only"],
    releaseAfterMs: dur("release-after"),
    place: values.place ?? process.env.STAGEHAND_PLACE,
    sessions: { idleTimeoutMs: dur("idle-timeout"), startTimeoutMs: dur("launch-timeout") },
  });
  if (values["broker-only"]) {
    await daemon.start().catch((e) => {
      process.stderr.write(`stagehand-mcp: broker not listening: ${daemon.brokerError ?? (e as Error).message}\n`);
    });
    return;
  }
  // A failure nobody waited for must not take the session's daemon down.
  process.on("unhandledRejection", (e) => process.stderr.write(`[stagehand] unhandled: ${e instanceof Error ? (e.stack ?? e.message) : String(e)}\n`));
  // MCP first: clients give up on a server that is slow to answer, and Studio is only looked for when needed.
  const server = createMcpServer(daemon);
  await server.connect(new StdioServerTransport());
  const shutdown = async () => {
    await daemon.sessions.end("daemon shutdown").catch(() => {});
    await daemon.stop().catch(() => {});
    process.exit(0);
  };
  process.stdin.on("close", () => void shutdown());
  process.on("SIGINT", () => void shutdown());
  process.on("SIGTERM", () => void shutdown());
}

main().catch((e) => {
  process.stderr.write(`stagehand-mcp: ${(e as Error).message}\n`);
  process.exit(1);
});
