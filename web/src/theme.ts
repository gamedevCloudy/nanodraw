// Values copied from @excalidraw/excalidraw's index.css (:root / .excalidraw.theme--dark) so sidebar and canvas read as one surface. Light err, dark err and dark muted adjusted for WCAG 4.5:1 (contrast.test.ts).
export type Theme = "light" | "dark";
export const palette = {
  light: { bg: "#ffffff", border: "#f1f0ff", text: "#1b1b1f", muted: "#5c5c5c", row: "#e3e2fe", rowText: "#030064", btn: "#e9ecef", accent: "#6965db", accentText: "#ffffff", err: "#a63d3a" },
  dark: { bg: "#232329", border: "#31303b", text: "#e3e3e8", muted: "#c3c3c3", row: "#4f4d6f", rowText: "#e0dfff", btn: "#363636", accent: "#a8a5ff", accentText: "#121212", err: "#ffbab8" },
};
export const canvasBg = { light: "#ffffff", dark: "#121212" };

// Storage can throw (disabled, sandboxed); a lost preference must never break the UI.
export const readPref = (k: string): string | null => { try { return localStorage.getItem(k); } catch { return null; } };
export const writePref = (k: string, v: string): void => { try { localStorage.setItem(k, v); } catch { /* not persisted */ } };

export type ThemeMode = "system" | "light" | "dark";
export type DrawStyle = "clean" | "hand";

const KEY = "nanodraw.theme";
const STYLE_KEY = "nanodraw.style";
const GRID_KEY = "nanodraw.grid";
const system = (): Theme => (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
const saved = readPref(KEY);
let mode: ThemeMode = saved === "light" || saved === "dark" ? saved : "system";
let theme: Theme = mode === "system" ? system() : mode;
const subs = new Set<() => void>();
const drawSubs = new Set<() => void>();
const notify = () => subs.forEach((f) => f());
export const getTheme = () => theme;
export const getThemeMode = () => mode;
export const subscribeTheme = (f: () => void) => (subs.add(f), () => { subs.delete(f); });
export function setThemeMode(m: ThemeMode): void {
  mode = m;
  if (m === "system") { try { localStorage.removeItem(KEY); } catch { /* not persisted */ } }
  else writePref(KEY, m);
  theme = m === "system" ? system() : m;
  notify();
}
export function toggleTheme(): void {
  setThemeMode(theme === "dark" ? "light" : "dark");
}

try {
  matchMedia("(prefers-color-scheme: dark)").addEventListener?.("change", () => {
    if (mode !== "system") return;
    theme = system();
    notify();
  });
} catch { /* matchMedia missing */ }

export const getDrawStyle = (): DrawStyle => (readPref(STYLE_KEY) === "hand" ? "hand" : "clean");
export const getGrid = (): boolean => readPref(GRID_KEY) !== "0";
export const subscribeDraw = (f: () => void) => (drawSubs.add(f), () => { drawSubs.delete(f); });
const notifyDraw = () => drawSubs.forEach((f) => f());
export function setDrawStyle(s: DrawStyle): void {
  writePref(STYLE_KEY, s);
  notifyDraw();
}
export function setGrid(on: boolean): void {
  writePref(GRID_KEY, on ? "1" : "0");
  notifyDraw();
}
