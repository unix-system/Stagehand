import { describe, expect, it } from "vitest";
import { DESCRIBED, describeStep } from "../src/engine/describe.js";
import { Catalog } from "../src/spec/catalog.js";

const say = (verb: "do" | "wait" | "expect" | "lua" | "pause", name: string | null, params: Record<string, unknown> = {}) => describeStep({ verb, name, params });

describe("describeStep", () => {
  const entries = Catalog.load().entries().filter((e) => e.name !== "lua" && !e.name.startsWith("game."));

  it("has words for every action and condition of the catalog, and for nothing else", () => {
    const names = (kind: string) => entries.filter((e) => e.kind === kind).map((e) => e.name).sort();
    expect([...DESCRIBED.actions].sort()).toEqual(names("action"));
    expect([...DESCRIBED.conditions].sort()).toEqual(names("condition"));
  });

  it("copes with missing and unresolved params", () => {
    for (const e of entries) {
      expect(say(e.kind === "action" ? "do" : "expect", e.name)).not.toMatch(/undefined|NaN|\[object/);
      const refs = Object.fromEntries(Object.keys(e.params?.properties ?? {}).map((k) => [k, `$${k}`]));
      expect(say(e.kind === "action" ? "do" : "expect", e.name, refs)).not.toMatch(/undefined|NaN|\[object/);
    }
  });

  it("reads like English", () => {
    expect(say("do", "input.key", { code: "E" })).toBe("Press E");
    expect(say("do", "input.key", { code: "W", hold: "2s" })).toBe("Hold W for 2s");
    expect(say("do", "input.key", { code: "One" })).toBe("Press 1");
    expect(say("do", "input.key", { code: "LeftShift" })).toBe("Press Left Shift");
    expect(say("do", "session.wait", { duration: 8 })).toBe("Wait 8s");
    expect(say("do", "character.teleport", { to: [120, 5, -40] })).toBe("Teleport to 120, 5, -40");
    expect(say("do", "character.teleport", { to: "Workspace.Map.'Blue Spawn'" })).toBe("Teleport to Blue Spawn");
    expect(say("do", "gui.click", { target: "@p1.gui.Menu.PlayButton" })).toBe("Click PlayButton");
    expect(say("wait", "character.alive")).toBe("Wait until the character is alive");
    expect(say("expect", "player.onTeam", { team: "Blue" })).toBe("Check that the team is Blue");
    expect(say("expect", "player.attribute", { name: "Coins", op: "gte", value: 5 })).toBe("Check that Coins is at least 5");
    expect(say("expect", "instance.hasTag", { target: "@p1.character", tag: "Hostile" })).toBe("Check that p1's character is tagged Hostile");
    expect(say("expect", "instance.exists", { target: "Workspace.Enemies.*" })).toBe("Check that Enemies.* exists");
    expect(say("lua", null, { code: "return  workspace.Gravity" })).toBe("Run workspace.Gravity");
  });

  it("shows what a game hook gets", () => {
    expect(say("do", "game.cmdr", { command: "time set 12" })).toBe("Cmdr: time set 12");
    expect(say("do", "game.courtButton", { button: "Objection", phase: 2 })).toBe("Court button: button Objection, phase 2");
    expect(say("do", "game.goToMenu")).toBe("Go to menu");
    expect(say("wait", "game.roundState", { state: "ended" })).toBe("Wait for round state: ended");
  });
});
