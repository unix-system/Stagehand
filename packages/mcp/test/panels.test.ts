import { describe, expect, it } from "vitest";
import { TestPanels } from "../src/broker/native/panels.js";
import { windowRequests, type StudioWindow } from "../src/broker/native/windows.js";

const panel = (objectName: string, extra: Partial<StudioWindow> = {}): StudioWindow => ({
  windowId: objectName,
  kind: "panel",
  label: objectName,
  objectName,
  visible: true,
  floating: false,
  bounds: { x: 0, y: 0, width: 300, height: 200 },
  tabGroup: [],
  ...extra,
});
const EDIT = "edit_user_Stagehand.rbxm_StagehandRunProgress";
const PLAY = "play_user_Stagehand.rbxm_StagehandRunProgress";

/** Studio processes by pid; `show` makes a panel float unless `docks` says Studio places it itself. */
function studios(windows: Record<number, StudioWindow[]>, docks = false) {
  const log: string[] = [];
  return {
    log,
    windows,
    sdk: {
      listInstances: async () => Object.keys(windows).map((pid) => ({ pid: Number(pid) })),
      windows: async (pid: number, requests: Array<Record<string, any>>) =>
        requests.map((r) => {
          if (!windows[pid]) throw new Error("no pipe");
          if (r.action === "list") return { windows: structuredClone(windows[pid]) };
          log.push([pid, r.command, r.targetWindowId ?? (r.bounds ? JSON.stringify(r.bounds) : null)].filter((x) => x !== null).join(" "));
          const w = windows[pid]!.find((x) => x.windowId === r.windowId)!;
          if (r.command === "show") Object.assign(w, { visible: true, floating: !docks });
          return {};
        }),
    },
  };
}

describe("test panels", () => {
  it("a panel that comes up floating goes next to the neighbour of the Edit panel, once", async () => {
    const s = studios({
      1: [
        panel(EDIT, { bounds: { x: 0, y: 400, width: 300, height: 200 } }),
        panel("Explorer", { bounds: { x: 0, y: 0, width: 300, height: 190 } }),
        panel("Toolbox", { bounds: { x: 0, y: 200, width: 300, height: 195 } }),
        panel("Output", { bounds: { x: 310, y: 400, width: 900, height: 200 } }),
      ],
    });
    const p = new TestPanels({ sdk: s.sdk, pid: 1, players: 1, retryMs: 5 });
    await s.sdk.listInstances();
    await new Promise((r) => setTimeout(r, 5));
    Object.assign(s.windows[1]![0]!, { visible: false, bounds: { x: 0, y: 0, width: 0, height: 0 } }); // hidden during Play
    const shown = p.reveal();
    await new Promise((r) => setTimeout(r, 15));
    s.windows[1]!.push(panel(PLAY, { visible: false })); // created a moment after the node attached
    await shown;
    expect(s.log).toEqual(["1 show", "1 tabify Toolbox"]);
    await p.reveal();
    expect(s.log).toHaveLength(2); // closed by the user since? then it stays closed
  });

  it("leaves a panel alone that Studio docked, and puts a floating one where the Edit panel floats", async () => {
    const a = studios({ 1: [panel(EDIT), panel(PLAY, { visible: false })] }, true);
    await new TestPanels({ sdk: a.sdk, pid: 1, players: 1, retryMs: 5 }).reveal();
    expect(a.log).toEqual(["1 show"]);
    const b = studios({ 1: [panel(EDIT, { floating: true, bounds: { x: 9, y: 9, width: 340, height: 460 } }), panel(PLAY, { visible: false })] });
    await new TestPanels({ sdk: b.sdk, pid: 1, players: 1, retryMs: 5 }).reveal();
    expect(b.log).toEqual(["1 show", '1 bounds {"x":9,"y":9,"width":340,"height":460}']);
  });

  it("shows it in every multiplayer client window and leaves other Studios alone", async () => {
    const s = studios({ 1: [panel(EDIT)], 7: [panel(PLAY, { visible: false })] });
    const p = new TestPanels({ sdk: s.sdk, pid: 1, players: 2, retryMs: 5 });
    await new Promise((r) => setTimeout(r, 5));
    s.windows[20] = []; // the server window has no client panel
    s.windows[21] = [panel(PLAY, { visible: false }), panel("Output", { bounds: { x: 0, y: 500, width: 900, height: 200 } })];
    const first = p.reveal();
    await new Promise((r) => setTimeout(r, 10));
    s.windows[22] = [panel(PLAY, { visible: false })];
    await Promise.all([first, p.reveal()]);
    expect(s.log.sort()).toEqual(["21 show", "21 tabify Output", "22 show"]);
  });

  it("a Studio without window control is reported, not thrown", async () => {
    const log: string[] = [];
    const sdk = { listInstances: async () => [{ pid: 1 }], windows: async () => Promise.reject(new Error("this Studio build has no window control")) };
    await new TestPanels({ sdk, pid: 1, players: 1, retryMs: 1, log: (m) => log.push(m) }).reveal();
    expect(log).toEqual(["test panels: this Studio build has no window control"]);
  });
});

describe("window requests", () => {
  const load = (version: number) => {
    const ops: string[] = [];
    let closed = 0;
    const conn = {
      request: async (op: string, p?: Record<string, unknown>) => {
        ops.push(op);
        return op === "native_target" ? { windowControlVersion: version } : { artifactId: "result", of: p };
      },
      close: () => closed++,
    };
    return {
      ops,
      closed: () => closed,
      load: async (f: string) => (f === "wire.js" ? { PipeWire: { open: async () => conn } } : { resolveResponse: async (_: unknown, r: any) => ({ full: r.of.action }) }),
    };
  };

  it("reads large answers in full and closes the connection", async () => {
    const m = load(1);
    expect(await windowRequests(m.load, 1, [{ action: "list" }, { action: "control" }])).toEqual([{ full: "list" }, { full: "control" }]);
    expect(m.closed()).toBe(1);
  });

  it("refuses a Studio with another window control version", async () => {
    const m = load(2);
    await expect(windowRequests(m.load, 1, [{ action: "list" }])).rejects.toThrow(/no window control/);
    expect(m.ops).toEqual(["native_target"]);
    expect(m.closed()).toBe(1);
  });
});
