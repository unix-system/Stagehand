// Runs under the Windows Node.js, started by a daemon in WSL (remote.ts). It loads the channel SDK, which can
// open Studio's named pipes there, and serves it over stdin and stdout as JSON lines:
//   → { id, m, a }            call method m with arguments a
//   ← { id, r } | { id, e }   its result, or the error message (kept verbatim: the caller reads its wording)
//   ← { ev, c, … }            an event of connection c: `changed` (channel h) or `lost` (error e)
//   ← { ready } | { fatal }   once, at start
// It exits when stdin closes, so it never outlives the daemon.
import path from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";
import type { ChannelSdk, PluginChannelsLike } from "./bridge.js";
import { adaptSdk, type SdkModule } from "./windows.js";

type Json = Record<string, unknown>;

export function serve(sdk: ChannelSdk, write: (msg: Json) => void): (line: string) => void {
  const conns = new Map<number, PluginChannelsLike>();
  let next = 0;
  const conn = (id: unknown): PluginChannelsLike => {
    const c = conns.get(Number(id));
    if (!c) throw new Error("pipe connection lost");
    return c;
  };
  const methods: Record<string, (...a: any[]) => unknown> = { // JSON arguments, checked by the SDK
    list: () => sdk.listInstances(),
    windows: (pid: number, requests: Json[]) => sdk.windows!(pid, requests),
    connect: async (pid: number, credential?: string) => {
      const api = await sdk.connect(pid, credential ?? undefined);
      const c = ++next;
      conns.set(c, api);
      api.onChanged((h) => write({ ev: "changed", c, h }));
      api.onLost((e) => {
        conns.delete(c);
        write({ ev: "lost", c, e: e.message });
      });
      return { c, credential: api.credential, instance: api.instance };
    },
    discover: (c) => conn(c).discover(),
    open: (c, endpoint: string, key: string) => conn(c).open(endpoint, key),
    send: (c, channel: string, seq: number, data: string) => conn(c).send(channel, seq, data),
    read: (c, channel: string, cursor: number) => conn(c).read(channel, cursor),
    close: (c, channel: string) => conn(c).close(channel),
    disconnect: (c) => {
      const api = conns.get(Number(c));
      conns.delete(Number(c));
      api?.disconnect();
    },
  };
  return (line) => {
    if (!line.trim()) return;
    const { id, m, a } = JSON.parse(line) as { id: number; m: string; a?: unknown[] };
    Promise.resolve()
      .then(() => {
        const fn = methods[m];
        if (!fn) throw new Error(`unknown helper method ${m}`);
        return fn(...(a ?? []));
      })
      .then(
        (r) => write({ id, r: r ?? null }),
        (e: unknown) => write({ id, e: e instanceof Error ? e.message : String(e) }),
      );
  };
}

async function main(sdkFile: string): Promise<void> {
  const write = (msg: Json) => void process.stdout.write(`${JSON.stringify(msg)}\n`);
  try {
    const load = (f: string) => import(pathToFileURL(f).href) as Promise<unknown>;
    const mod = (await load(sdkFile)) as SdkModule;
    if (!mod.listInstances || !mod.PluginChannels) throw new Error(`${sdkFile} is not the channel SDK`);
    const handle = serve(adaptSdk(mod, (f) => load(path.join(path.dirname(sdkFile), f))), write);
    const lines = createInterface({ input: process.stdin });
    lines.on("line", handle);
    lines.on("close", () => process.exit(0));
    write({ ready: true });
  } catch (e) {
    write({ fatal: (e as Error).message });
    process.exit(1);
  }
}

// `node.exe native-helper.mjs --stagehand-sdk <plugin-channels.js>`; importing this module (tests) starts nothing.
const at = process.argv.indexOf("--stagehand-sdk");
if (at > 0 && process.argv[at + 1]) void main(process.argv[at + 1]!);
