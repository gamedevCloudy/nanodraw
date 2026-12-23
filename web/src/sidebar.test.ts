import { expect, test } from "vitest";
import { renameName } from "./rename";

test("renameName", () => {
  const p = "/d/a.excalidraw";
  expect(renameName(p, "a.excalidraw", "b")).toEqual({ name: "b.excalidraw" });
  expect(renameName(p, "a.excalidraw", " b.excalidraw ")).toEqual({ name: "b.excalidraw" });
  expect(renameName(p, "a.excalidraw", "a")).toBeNull();
  expect(renameName("/d/n.excalidraw.md", "n.excalidraw.md", "m")).toEqual({ name: "m.excalidraw.md" });
  expect(renameName(p, "a.excalidraw", "  ")).toHaveProperty("error");
  expect(renameName(p, "a.excalidraw", "x/y")).toHaveProperty("error");
  expect(renameName(p, "a.excalidraw", "x\\y")).toHaveProperty("error");
  expect(renameName(p, "a.excalidraw", "é".repeat(120))).toHaveProperty("error");
});
