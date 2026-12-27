// Which Studio belongs to a project: place ids and names read from its Rojo project files, plus the folder name.
import { readdirSync, readFileSync } from "node:fs";
import path from "node:path";

export interface PlaceHints {
  placeIds: Set<number>;
  /** Normalised names (see `normalizeName`). */
  names: Set<string>;
}

/** `"My Game (dev).rbxl"` → `"mygamedev"`. */
export function normalizeName(name: string): string {
  return name.toLowerCase().replace(/\.rbxlx?$/, "").replace(/[^a-z0-9]+/g, "");
}

/** Names every default project shares; they identify nothing. */
const GENERIC = new Set(["game", "place", "default", "place1", "baseplate", "src", "project"]);

export function readPlaceHints(root: string): PlaceHints {
  const hints: PlaceHints = { placeIds: new Set(), names: new Set() };
  const addName = (n: unknown) => {
    if (typeof n !== "string") return;
    const v = normalizeName(n);
    if (v.length >= 3 && !GENERIC.has(v)) hints.names.add(v);
  };
  addName(path.basename(path.resolve(root)));
  let files: string[] = [];
  try {
    files = readdirSync(root).filter((f) => f.endsWith(".project.json"));
  } catch {
    /* no such folder: the name alone has to do */
  }
  for (const f of files) {
    try {
      const p = JSON.parse(readFileSync(path.join(root, f), "utf8")) as Record<string, unknown>;
      addName(p.name);
      const ids = [p.placeId, ...(Array.isArray(p.servePlaceIds) ? p.servePlaceIds : [])];
      for (const id of ids) if (typeof id === "number" && id > 0) hints.placeIds.add(id);
    } catch {
      /* not a readable project file */
    }
  }
  return hints;
}

/** 2 = the project names this place id, 1 = the names match, 0 = nothing says they belong together. */
export function placeScore(hints: PlaceHints | null, place: { placeId: number; placeName: string }): number {
  if (!hints) return 0;
  if (place.placeId > 0 && hints.placeIds.has(place.placeId)) return 2;
  const name = normalizeName(place.placeName ?? "");
  if (!name) return 0;
  for (const h of hints.names) {
    if (h === name) return 1;
    if (h.length >= 5 && name.length >= 5 && (name.includes(h) || h.includes(name))) return 1;
  }
  return 0;
}
