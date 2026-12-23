import type { Row } from "./generated/bridge";
import { stemOf } from "./rename";
import { readPref, writePref } from "./theme";

export const RECENT_MAX = 5;
const KEY = "nanodraw.removed";
/** Path to its opened_at when it was removed; opening the file again makes it newer, which brings it back. */
export type Removed = Record<string, number>;
export const readRemoved = (): Removed => { try { return JSON.parse(readPref(KEY) ?? "{}") ?? {}; } catch { return {}; } };
export const writeRemoved = (r: Removed) => writePref(KEY, JSON.stringify(r));

/** The name without its extension; `tag` marks the formats that are not a plain .excalidraw file. */
export const nameOf = (r: Row) => stemOf(r.path, r.label);
export const tagOf = (r: Row) => (r.path.endsWith(".md") ? "md" : r.path.endsWith(".json") ? "json" : "");

/** The newest few that were not removed. The open file is always there. `rows` is newest first. */
export function recent(rows: Row[], removed: Removed): Row[] {
  const top = rows.filter((r) => r.active || !(r.opened_at <= (removed[r.path] ?? -1))).slice(0, RECENT_MAX);
  const open = rows.find((r) => r.active);
  return open && !top.includes(open) ? [...top.slice(0, RECENT_MAX - 1), open] : top;
}

/** Every word must appear in the name or folder, in any order. */
export function search(rows: Row[], q: string): Row[] {
  const words = q.toLowerCase().split(/\s+/).filter(Boolean);
  // Not the whole path: "draw" would match every draft through the app's own folder.
  return rows.filter((r) => { const t = `${r.path.split("/").at(-2) ?? ""} ${nameOf(r)} ${tagOf(r)}`.toLowerCase(); return words.every((w) => t.includes(w)); });
}
