import { EventEmitter } from "node:events";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { PassThrough } from "node:stream";
import { afterEach, describe, expect, it } from "vitest";
import { serve } from "../src/broker/native/helper.js";
import { HelperSdk } from "../src/broker/native/remote.js";
import { findSdkFile, isWsl } from "../src/broker/native/sdk.js";
import { placeScore, readPlaceHints } from "../src/broker/places.js";
import { PORT_RANGE } from "../src/broker/protocol.js";
import { Daemon, type DaemonOptions } from "../src/daemon.js";
import { FakeEdit, FakeStudio, until } from "./helpers/fakeChannel.js";
import { FakeNode } from "./helpers/fakeNode.js";

const open: Array<{ stop(): Promise<unknown> }> = [];
afterEach(async () => {
  for (const d of open.splice(0).reverse()) await d.stop();
});

const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), "sh-daemon-"));

function daemon(extra: Partial<DaemonOptions> = {}): Daemon {
  const d = new Daemon({
    root: tmp(),
    transport: "auto",
    lazy: true,
    port: 0,
    discoverMs: 50,
    channelSdk: { sdk: null, error: "none" },
    studioMcp: false,
    nativePollMs: 40,
    log: () => {},
    ...extra,
  });
  open.push(d);
  return d;
}

/** A Studio with the plugin on the native channel: its Edit node attaches as soon as a daemon links. */
function studio(pid: number, placeName: string): { studio: FakeStudio; edit: FakeEdit } {
  const s = new FakeStudio(pid);
  const edit = new FakeEdit(s);
  const onDown = s.onDown;
  s.onDown = (handle, msg) => {
    onDown(handle, msg);
    if (msg.t === "hello") {
      void edit.send({
        method: "POST",
        path: "/attach",
        body: { protocolVersion: 1, role: "edit", placeId: pid, placeName, pluginVersion: "t", transport: "native", instanceId: `i-${pid}` },
      }).then((r) => (edit.nodeId = r!.data.nodeId));
    }
  };
  return { studio: s, edit };
}

const sdkOf = (...all: FakeStudio[]) => ({
  sdk: {
    listInstances: async () => all.map((s) => ({ pid: s.pid })),
    connect: (pid: number, credential?: string) => all.find((s) => s.pid === pid)!.sdk().connect(pid, credential),
  },
  error: null,
});

async function editNode(d: Daemon, placeId: number, placeName: string): Promise<FakeNode> {
  const n = new FakeNode(`http://127.0.0.1:${d.broker.port}`, { role: "edit", placeId, placeName } as any);
  await n.attach();
  n.start();
  open.push({ stop: () => n.stop() });
  return n;
}

/** The first port of a free range of PORT_RANGE ports. */
async function freeRange(): Promise<number> {
  for (let base = 47_000 + Math.floor(Math.random() * 400) * 20; ; base += 20) {
    const free = await Promise.all(
      Array.from({ length: PORT_RANGE }, (_, i) =>
        new Promise<boolean>((resolve) => {
          const s = net.createServer().once("error", () => resolve(false));
          s.listen(base + i, "127.0.0.1", () => s.close(() => resolve(true)));
        }),
      ),
    );
    if (free.every(Boolean)) return base;
  }
}

describe("lazy daemon", () => {
  it("holds nothing until a tool needs Studio, prefers native, and then opens no port", async () => {
    const a = studio(11, "Alpha");
    const d = daemon({ channelSdk: sdkOf(a.studio) });
    expect(d.broker.listening).toBe(false);
    expect(a.studio.apis.size).toBe(0);
    await d.ensureStudio();
    expect(d.registry.findEdit()).toMatchObject({ transport: "native", placeName: "Alpha" });
    expect(d.broker.listening).toBe(false);
  });

  it("opens the port when native finds nothing, and releases everything when idle", async () => {
    const d = daemon({ releaseAfterMs: 80 });
    await d.ensureStudio();
    expect(d.broker.listening).toBe(true);
    await until(() => !d.broker.listening);
    await d.ensureStudio();
    expect(d.broker.listening).toBe(true);
  });

  it("a full port range: an idle daemon gives its port up, a busy one is named in the error", async () => {
    const port = await freeRange();
    const old = daemon({ port, root: tmp() });
    await old.ensureStudio();
    expect(old.broker.port).toBe(port);
    const blockers = await Promise.all(
      Array.from({ length: PORT_RANGE - 1 }, (_, i) => new Promise<net.Server>((resolve) => {
        const s = net.createServer((c) => c.destroy());
        s.listen(port + 1 + i, "127.0.0.1", () => resolve(s));
      })),
    );
    for (const s of blockers) open.push({ stop: () => new Promise<void>((r) => s.close(() => r())) });

    const next = daemon({ port });
    await next.ensureStudio();
    expect(next.broker.listening).toBe(false); // `old` was used a moment ago
    expect(next.brokerError).toContain(`${port}: the daemon of ${old.root} (idle for `);
    expect(next.brokerError).toContain("another program");

    (old as unknown as { lastUsed: number }).lastUsed -= 120_000;
    await next.ensureStudio();
    expect(next.broker.port).toBe(port);
    expect(next.broker.listening).toBe(true);
    expect(old.broker.listening).toBe(false);
  });
});

describe("choosing the Studio", () => {
  it("prefers the project's place over the newest, and keeps to the one that was asked for", async () => {
    const root = tmp();
    fs.writeFileSync(path.join(root, "default.project.json"), JSON.stringify({ name: "My Game", servePlaceIds: [22] }));
    const all = [studio(21, "Other"), studio(22, "Something"), studio(23, "Third")];
    const d = daemon({ root, channelSdk: sdkOf(...all.map((s) => s.studio)) });
    await d.ensureStudio(true);
    await until(() => d.registry.edits().length === 3);
    expect(d.registry.findEdit()!.placeId).toBe(22);
    await d.useStudio("third");
    expect(d.registry.findEdit()!.placeId).toBe(23);
    await d.useStudio();
    expect(d.registry.findEdit()!.placeId).toBe(23);
    await expect(d.useStudio("nowhere")).rejects.toThrow(/no attached Studio matches place "nowhere"; open: .*"Third" \(23\)/);
    expect(d.registry.findEdit()!.placeId).toBe(23);
  });

  it("a configured place that is not open is an error, not another Studio", async () => {
    const d = daemon({ place: "Palace" });
    await d.ensureStudio();
    await editNode(d, 5, "Tower");
    await expect(d.useStudio()).rejects.toThrow(/the configured place "Palace" \(--place\); open: "Tower" \(5\)/);
    await d.useStudio("tower");
    expect(d.registry.findEdit()!.placeName).toBe("Tower");
  });

  it("reads place ids and names from Rojo projects and ignores generic names", () => {
    const root = path.join(tmp(), "buckingham-palace");
    fs.mkdirSync(root);
    fs.writeFileSync(path.join(root, "default.project.json"), JSON.stringify({ name: "game", servePlaceIds: [7] }));
    fs.writeFileSync(path.join(root, "broken.project.json"), "{");
    const hints = readPlaceHints(root);
    expect(placeScore(hints, { placeId: 7, placeName: "x" })).toBe(2);
    expect(placeScore(hints, { placeId: 0, placeName: "Buckingham Palace [DEV].rbxl" })).toBe(1);
    expect(placeScore(hints, { placeId: 0, placeName: "game" })).toBe(0);
    expect(placeScore(hints, { placeId: 8, placeName: "" })).toBe(0);
  });
});

describe("Windows helper for WSL", () => {
  /** The helper's own `serve` behind a fake child process. */
  function helper(sdk: Parameters<typeof serve>[0]) {
    const children: any[] = [];
    const h = new HelperSdk({
      node: "node.exe",
      script: "",
      sdkFile: "",
      spawn: () => {
        const child: any = Object.assign(new EventEmitter(), { stdin: new PassThrough(), stdout: new PassThrough(), kill: () => {}, unref: () => {} });
        const handle = serve(sdk, (m) => void child.stdout.write(`${JSON.stringify(m)}\n`));
        child.stdin.on("data", (d: Buffer) => d.toString().split("\n").forEach(handle));
        child.stdout.write('{"ready":true}\n');
        children.push(child);
        return child;
      },
    });
    return { h, children };
  }

  it("carries a whole native link", async () => {
    const a = studio(31, "Alpha");
    const { h } = helper(a.studio.sdk());
    const d = daemon({ channelSdk: { sdk: h, error: null, via: "wsl-helper" } });
    await d.ensureStudio();
    const node = d.registry.findEdit()!;
    expect(node.transport).toBe("native");
    expect(await d.registry.send(node.nodeId, "ping", {}, { timeoutMs: 2_000 })).toEqual({ pong: true });
  });

  it("a helper that dies loses its connections and is started again by the next call", async () => {
    const a = studio(32, "Alpha");
    const { h, children } = helper(a.studio.sdk());
    const conn = await h.connect(32);
    let lost = "";
    conn.onLost((e) => (lost = e.message));
    children[0].emit("exit", 1);
    expect(lost).toMatch(/pipe helper disconnected \(it exited with code 1\)/);
    await expect(conn.discover()).rejects.toThrow(/disconnected/);
    expect(await h.listInstances()).toEqual([{ pid: 32 }]);
    expect(children).toHaveLength(2);
  });

  it("passes the SDK's error messages on word for word", async () => {
    const s = new FakeStudio(33);
    s.refuse = true;
    await expect(helper(s.sdk()).h.connect(33)).rejects.toThrow("Studio does not advertise pluginChannelsV1");
  });

  it("finds the SDK next to a parent folder, and tells WSL from Linux", () => {
    const base = tmp();
    const file = path.join(base, "roblox-assistant/assistant_bridge/dist/src/plugin-channels.js");
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, "");
    expect(findSdkFile({}, path.join(base, "Stagehand/packages/mcp/dist"))).toBe(file);
    expect(findSdkFile({ RML_BRIDGE_SDK: "C:/x.js" }, base)).toBe("C:/x.js");
    expect(isWsl("linux", "6.18.0-microsoft-standard-WSL2")).toBe(true);
    expect(isWsl("linux", "6.18.0-generic")).toBe(false);
  });
});
