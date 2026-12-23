import { describe, expect, it } from "vitest";
import { acceptExts, mimeOf, saveName } from "./native";

describe("native", () => {
  it("maps accept to extensions", () => {
    expect(acceptExts("image/png,.JPG")).toEqual(["png", "jpg"]);
    expect(acceptExts("image/*")).toContain("webp");
    expect(acceptExts("*/*,.png")).toEqual([]);
    expect(acceptExts("")).toEqual([]);
    expect(acceptExts(".a b,x/unknown,.excalidrawlib")).toEqual(["excalidrawlib"]);
  });
  it("finds a mime from a name", () => {
    expect(mimeOf("a.b.JPEG")).toBe("image/jpeg");
    expect(mimeOf("noext")).toBe("application/octet-stream");
  });
  it("suggests a .excalidraw name", () => {
    expect(saveName("Untitled-3.excalidraw")).toBe("Untitled-3.excalidraw");
    expect(saveName("notes.excalidraw.md")).toBe("notes.excalidraw");
    expect(saveName("flow.json")).toBe("flow.excalidraw");
    expect(saveName("")).toBe("Untitled.excalidraw");
  });
});
