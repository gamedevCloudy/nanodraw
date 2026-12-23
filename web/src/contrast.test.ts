import { expect, test, vi } from "vitest";

vi.stubGlobal("matchMedia", () => ({ matches: false })); // theme.ts reads it at module load
const { palette } = await import("./theme");

const lum = (h: string) => {
  const c = [1, 3, 5].map((i) => parseInt(h.slice(i, i + 2), 16) / 255).map((v) => (v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4));
  return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
};
const ratio = (a: string, b: string) => { const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p); return (x + 0.05) / (y + 0.05); };

// color-mix(in srgb, a p%, b) as hex, mirroring sidebar.css hover/press backgrounds.
const mix = (a: string, p: number, b: string) => "#" + [1, 3, 5].map((i) => Math.round(parseInt(a.slice(i, i + 2), 16) * p + parseInt(b.slice(i, i + 2), 16) * (1 - p)).toString(16).padStart(2, "0")).join("");

// [foreground, background] pairs actually rendered by Sidebar.
const pairs: [string, string][] = [["text", "bg"], ["muted", "bg"], ["err", "bg"], ["rowText", "row"], ["muted", "row"], ["text", "btn"], ["accentText", "accent"], ["accent", "bg"]];
// Derived backgrounds: row/icon hover (text 10%), press (text 18%), primary hover (accent 85% + text), primary press (70%).
const derived: Record<string, (P: Record<string, string>) => string> = {
  hover: (P) => mix(P.text, 0.1, P.bg), press: (P) => mix(P.text, 0.18, P.bg),
  accentHover: (P) => mix(P.accent, 0.85, P.text), accentPress: (P) => mix(P.accent, 0.7, P.text),
  btnHover: (P) => mix(P.btn, 0.85, P.text),
};
const more: [string, string][] = [["muted", "hover"], ["muted", "press"], ["text", "hover"], ["err", "row"], ["err", "hover"], ["accentText", "accentHover"], ["accentText", "accentPress"], ["text", "btnHover"]];
for (const th of ["light", "dark"] as const)
  for (const [f, b] of [...pairs, ...more])
    test(`${th} ${f} on ${b} >= 4.5`, () => {
      const P = palette[th] as Record<string, string>;
      const bg = derived[b] ? derived[b](P) : P[b];
      const r = ratio(P[f], bg);
      console.log(`RATIO ${th} ${f} on ${b} ${r.toFixed(2)}`);
      expect(r).toBeGreaterThanOrEqual(4.5);
    });
