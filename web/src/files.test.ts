import { expect, test, vi } from "vitest";
vi.stubGlobal("matchMedia", () => ({ matches: false, addEventListener() {} }));
const { nameOf, recent, search, tagOf } = await import("./files");

const row = (n: number, o = {}) => ({ path: `/work/f${n}.excalidraw`, label: `f${n}.excalidraw`, active: false, count: 1, opened_at: 100 - n, ...o });
const rows = Array.from({ length: 8 }, (_, i) => row(i));
const names = (r: { path: string }[]) => r.map((x) => x.path.slice(6, 8)).join();

test("recent keeps the newest five, skips removed ones, and always has the open file", () => {
  expect(names(recent(rows, {}))).toBe("f0,f1,f2,f3,f4");
  expect(names(recent(rows, { "/work/f1.excalidraw": 99 }))).toBe("f0,f2,f3,f4,f5");
  expect(names(recent(rows, { "/work/f1.excalidraw": 50 }))).toBe("f0,f1,f2,f3,f4"); // opened again since
  expect(names(recent([...rows.slice(0, 7), row(7, { active: true })], {}))).toBe("f0,f1,f2,f3,f7");
});
test("search matches every word, in any order", () => {
  const r = ["call-intel", "call-notes"].map((n) => row(1, { path: `/nanodraw/work/${n}.excalidraw`, label: `${n}.excalidraw` }));
  expect(search(r, "INTEL call")).toHaveLength(1);
  expect(search(r, "call")).toHaveLength(2);
  expect(search(r, "work notes")).toHaveLength(1);
  expect(search(r, "draw")).toHaveLength(0);
});
test("names drop the extension", () => {
  expect(nameOf(row(1))).toBe("f1");
  const md = row(1, { path: "/a/n.excalidraw.md", label: "n.excalidraw.md" });
  expect([nameOf(md), tagOf(md), tagOf(row(1))]).toEqual(["n", "md", ""]);
});
