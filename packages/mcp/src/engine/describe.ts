// Plain-English step titles for the person who watches a run in Studio ("Press E", not "do input.key as p1").
// The player is not part of a title: the widget shows it next to the step.
import { formatDuration, parseDuration } from "../spec/values.js";
import { collapseCode } from "./compile.js";
import type { PlanStep } from "./plan.js";

type Params = Record<string, unknown>;
const MAX_VALUE = 40;
const MAX_TITLE = 90;

const cut = (s: string, max: number) => (s.length > max ? `${s.slice(0, max - 1)}…` : s);

/** "Workspace.Map.'Blue Door'" -> "Blue Door", "@p1.character" -> "p1's character", "tag:Lamp[]" -> "Lamp". */
function target(v: unknown): string {
  if (typeof v !== "string") return value(v);
  const s = v.replace(/\[\]$/, "");
  if (s.startsWith("tag:")) return cut(s.slice(4), MAX_VALUE);
  const parts = s.match(/(?:'[^']*'|\[[^\]]*\]|[^.'[])+/g) ?? [s];
  const last = parts.at(-1)!.replace(/^'([^']*)'$/, "$1");
  const actor = /^@(\w+)$/.exec(parts[0]!)?.[1];
  if (actor && parts.length <= 2) return parts.length === 1 || last === "player" ? actor : `${actor}'s ${last}`;
  // A wildcard alone says nothing: keep what it is in.
  if (/^\*/.test(last) && parts.length > 1) return cut(`${parts.at(-2)!}.${last}`, MAX_VALUE);
  return cut(last, MAX_VALUE);
}

function value(v: unknown): string {
  if (v === null || v === undefined) return "nothing";
  if (Array.isArray(v)) return cut(v.map(value).join(", "), MAX_VALUE);
  if (typeof v === "object") return cut(JSON.stringify(v), MAX_VALUE);
  return cut(String(v).replace(/\s+/g, " ").trim(), MAX_VALUE);
}

function place(v: unknown): string {
  if (v && typeof v === "object" && !Array.isArray(v) && "pos" in v) return value((v as Params).pos);
  return typeof v === "string" ? target(v) : value(v);
}

function duration(v: unknown): string {
  try {
    return formatDuration(parseDuration(v as string | number));
  } catch {
    return value(v);
  }
}

const DIGITS = ["Zero", "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine"];
/** "One" -> "1", "LeftShift" -> "Left Shift". */
function key(v: unknown): string {
  const digit = DIGITS.indexOf(String(v));
  return digit >= 0 ? String(digit) : value(v).replace(/([a-z])([A-Z])/g, "$1 $2");
}

const OPS: Record<string, string> = { ne: "not ", gt: "more than ", gte: "at least ", lt: "less than ", lte: "at most ", contains: "something with ", matches: "like " };
/** "is Blue", "is at least 3". */
const is = (p: Params) => `is ${OPS[String(p.op ?? "eq")] ?? ""}${value(p.value)}`;

const ACTIONS: Record<string, (p: Params) => string> = {
  "session.wait": (p) => `Wait ${duration(p.duration)}`,
  "session.addPlayers": (p) => `Add ${value(p.count)} more player(s)`,
  "session.disconnect": () => "Leave the game",
  "player.setTeam": (p) => `Join team ${value(p.team)}`,
  "player.respawn": () => "Respawn",
  "player.setAttribute": (p) => `Set ${value(p.name)} to ${value(p.value)}`,
  "player.giveTool": (p) => `Get the ${value(p.tool)}`,
  "player.setLeaderstat": (p) => `Set ${value(p.stat)} to ${value(p.value)}`,
  "character.teleport": (p) => `Teleport to ${place(p.to)}`,
  "character.moveTo": (p) => `Walk to ${place(p.to)}`,
  "character.jump": () => "Jump",
  "character.equipTool": (p) => `Take out the ${value(p.tool)}`,
  "character.unequip": () => "Put the tool away",
  "character.setHealth": (p) => `Set health to ${value(p.value)}`,
  "character.kill": () => "Kill the character",
  "input.key": (p) => (p.hold === undefined ? `Press ${key(p.code)}` : `Hold ${key(p.code)} for ${duration(p.hold)}`),
  "input.click": (p) => `Click ${p.target !== undefined ? target(p.target) : p.position !== undefined ? `at ${value(p.position)}` : "the mouse"}`,
  "input.mouseMove": () => "Move the mouse",
  "input.text": (p) => `Type "${value(p.text)}"`,
  "input.move": (p) => `Move ${value(p.direction)} for ${duration(p.duration)}`,
  "gui.click": (p) => `Click ${target(p.target)}`,
  "gui.setText": (p) => `Type "${value(p.text)}" into ${target(p.target)}`,
  "remote.fire": (p) => `Send ${value(p.name)} to the server`,
  "remote.invoke": (p) => `Ask the server for ${value(p.name)}`,
  "remote.fireClient": (p) => `Send ${value(p.name)} to the player`,
  "instance.set": (p) => `Set ${value(p.prop)} of ${target(p.target)} to ${value(p.value)}`,
  "instance.setAttribute": (p) => `Set ${value(p.name)} of ${target(p.target)} to ${value(p.value)}`,
  "instance.addTag": (p) => `Tag ${target(p.target)} as ${value(p.tag)}`,
  "instance.removeTag": (p) => `Remove the tag ${value(p.tag)} from ${target(p.target)}`,
  "instance.destroy": (p) => `Delete ${target(p.target)}`,
  "instance.clone": (p) => `Copy ${target(p.target)} into ${target(p.parent)}`,
  "instance.call": (p) => `Call ${value(p.method)} on ${target(p.target)}`,
};

/** Read after "Wait until " or "Check that ". */
const CONDITIONS: Record<string, (p: Params) => string> = {
  "player.onTeam": (p) => `the team is ${value(p.team)}`,
  "player.count": (p) => `the number of players ${is(p)}`,
  "player.exists": () => "the player is in the game",
  "player.attribute": (p) => `${value(p.name)} ${is(p)}`,
  "character.loaded": () => "the character has loaded",
  "character.alive": () => "the character is alive",
  "character.dead": () => "the character is dead",
  "character.near": (p) => `the character is near ${place(p.to)}`,
  "character.hasTool": (p) => (p.equipped === true ? `the ${value(p.tool)} is in hand` : p.equipped === false ? `the ${value(p.tool)} is put away` : `the player has the ${value(p.tool)}`),
  "character.health": (p) => `health ${is(p)}`,
  "gui.visible": (p) => `${target(p.target)} is visible`,
  "gui.text": (p) => `the text of ${target(p.target)} ${is(p)}`,
  "instance.exists": (p) => `${target(p.target)} exists`,
  "instance.hasTag": (p) => `${target(p.target)} is tagged ${value(p.tag)}`,
  "instance.property": (p) => `${value(p.prop)} of ${target(p.target)} ${is(p)}`,
  "instance.attribute": (p) => `${value(p.name)} of ${target(p.target)} ${is(p)}`,
  "instance.childCount": (p) => `the number of children of ${target(p.target)} ${is(p)}`,
  "log.matches": (p) => `the Output shows "${value(p.pattern)}"`,
  "log.noErrors": () => "no script made an error",
};

/** "game.courtButton" -> "court button". */
const words = (name: string) =>
  name
    .replace(/^game\./, "")
    .replace(/[._]+/g, " ")
    .replace(/([a-z\d])([A-Z])/g, (_, a: string, b: string) => `${a} ${b.toLowerCase()}`);

/** Game hooks: the name in words and the values, e.g. "Cmdr: time set 12". */
function hook(name: string, p: Params): string {
  const entries = Object.entries(p).filter(([, v]) => v !== undefined && v !== null);
  const args = entries.length === 1 ? value(entries[0]![1]) : entries.map(([k, v]) => `${words(k)} ${value(v)}`).join(", ");
  return words(name) + (args ? `: ${args}` : "");
}

export function describeStep(step: Pick<PlanStep, "verb" | "name" | "params">): string {
  const { verb, name, params } = step;
  const code = () => collapseCode(String(params.code ?? ""), 70);
  let s: string;
  if (verb === "pause") s = "Your turn";
  else if (verb === "lua" || name === null) s = `Run ${code()}`;
  else if (verb === "do") s = ACTIONS[name]?.(params) ?? hook(name, params);
  else {
    const what = name === "lua" ? code() : CONDITIONS[name]?.(params);
    s = what ? `${verb === "wait" ? "Wait until" : "Check that"} ${what}` : `${verb === "wait" ? "Wait for" : "Check"} ${hook(name, params)}`;
  }
  return cut(s.charAt(0).toUpperCase() + s.slice(1), MAX_TITLE);
}

/** Entries with a title of their own (tests compare this with the catalog). */
export const DESCRIBED = { actions: Object.keys(ACTIONS), conditions: Object.keys(CONDITIONS) };
