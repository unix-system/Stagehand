// Brings the "Stagehand Progress" panel into view in the windows of a test. Studio gives every test DataModel its
// own copy of a plugin's panel, creates it hidden, and forgets it when the test ends. A plugin cannot dock a panel
// itself, so the daemon does it through the bridge's window control, next to where the Edit panel sits.
import type { ChannelSdk } from "./bridge.js";
import type { Bounds, StudioWindow } from "./windows.js";

export interface TestPanelsOptions {
  sdk: Pick<ChannelSdk, "listInstances" | "windows">;
  /** Studio process that launches the test. A Play test runs in it; multiplayer clients are processes of their own. */
  pid: number;
  players: number;
  log?: (m: string) => void;
  retryMs?: number;
}

const EDIT_PANEL = /^edit_.*_StagehandRunProgress$/;
const TEST_PANEL = /^(?!edit_).*_StagehandRunProgress$/;
/** A test window creates its panel shortly after its node attached. */
const TRIES = 8;

interface Spot {
  floating: boolean;
  bounds: Bounds;
  /** Object names of the panels next to it, best first. */
  near: string[];
}

const docked = (w: StudioWindow): boolean => w.kind === "panel" && w.visible && !w.floating && (w.bounds?.width ?? 0) > 0;

/** Panels in the column `at` sits in, the vertically closest first. */
function neighbours(windows: StudioWindow[], at: Bounds): string[] {
  const distance = (b: Bounds) => Math.min(Math.abs(b.y - (at.y + at.height)), Math.abs(at.y - (b.y + b.height)));
  return windows
    .filter((w) => docked(w) && !/_StagehandRunProgress$/.test(w.objectName ?? "") && Math.abs(w.bounds!.x - at.x) < 8 && Math.abs(w.bounds!.width - at.width) < 8)
    .sort((a, b) => distance(a.bounds!) - distance(b.bounds!))
    .map((w) => w.objectName ?? "");
}

export class TestPanels {
  private readonly before: Promise<{ pids: Set<number>; spot: Spot | null }>;
  private readonly shown = new Set<number>();
  private working: Promise<void> | null = null;
  private again = false;

  /** Create it before the launch: it notes the open Studio processes and where the Edit panel sits. */
  constructor(private readonly opts: TestPanelsOptions) {
    this.before = Promise.all([opts.sdk.listInstances(), this.list(opts.pid).catch(() => [])]).then(([all, windows]) => ({
      pids: new Set(all.map((i) => i.pid)),
      spot: this.spotOf(windows),
    }));
    this.before.catch(() => {});
  }

  /** Call when a client node attached. Panels that were shown once are left alone: the user may have closed them. */
  reveal(): Promise<void> {
    if (this.working) this.again = true;
    this.working ??= this.run()
      .catch((e: unknown) => this.opts.log?.(`test panels: ${(e as Error).message}`))
      .finally(() => (this.working = null));
    return this.working;
  }

  private async list(pid: number): Promise<StudioWindow[]> {
    const [r] = await this.opts.sdk.windows!(pid, [{ action: "list" }]);
    return (r?.windows as StudioWindow[] | undefined) ?? [];
  }

  private spotOf(windows: StudioWindow[]): Spot | null {
    const edit = windows.find((w) => EDIT_PANEL.test(w.objectName ?? "") && w.visible && w.bounds);
    if (!edit) return null;
    const tabs = windows.filter((w) => edit.tabGroup?.includes(w.windowId)).map((w) => w.objectName ?? "");
    return { floating: edit.floating === true, bounds: edit.bounds!, near: [...tabs, ...neighbours(windows, edit.bounds!)] };
  }

  private async run(): Promise<void> {
    const { pids, spot } = await this.before;
    for (let left = TRIES; left > 0 && this.shown.size < this.opts.players; left--) {
      const candidates = this.opts.players === 1 ? [this.opts.pid] : (await this.opts.sdk.listInstances()).map((i) => i.pid).filter((p) => !pids.has(p));
      // One Studio that hangs or refuses the connection must not keep the others' panels hidden.
      const results = await Promise.allSettled(candidates.filter((p) => !this.shown.has(p)).map((p) => this.show(p, spot)));
      for (const r of results) if (r.status === "rejected" && left === 1) throw r.reason;
      if (this.shown.size >= this.opts.players) return;
      if (this.again) left = TRIES;
      this.again = false;
      await new Promise((r) => setTimeout(r, this.opts.retryMs ?? 700));
    }
  }

  private async show(pid: number, spot: Spot | null): Promise<void> {
    const panel = (await this.list(pid)).find((w) => TEST_PANEL.test(w.objectName ?? ""));
    if (!panel) return;
    const windowId = panel.windowId;
    const [, listed] = await this.opts.sdk.windows!(pid, [{ action: "control", windowId, command: "show" }, { action: "list" }]);
    this.shown.add(pid);
    const windows = (listed?.windows as StudioWindow[] | undefined) ?? [];
    if (!windows.find((w) => w.windowId === windowId)?.floating) return; // Studio docked it
    if (spot?.floating) {
      if (pid === this.opts.pid) await this.opts.sdk.windows!(pid, [{ action: "control", windowId, command: "bounds", bounds: spot.bounds }]);
      return;
    }
    const byName = (spot?.near ?? []).map((n) => windows.find((w) => w.objectName === n && docked(w)));
    const leftmost = windows.filter(docked).sort((a, b) => a.bounds!.x - b.bounds!.x || b.bounds!.y - a.bounds!.y);
    const target = [...byName, ...leftmost].find((w) => w);
    if (target) await this.opts.sdk.windows!(pid, [{ action: "control", windowId, command: "tabify", targetWindowId: target.windowId }]);
  }
}
