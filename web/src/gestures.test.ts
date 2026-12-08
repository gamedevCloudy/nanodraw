import { afterEach, expect, test, vi } from "vitest";
import { devicePixels, installCanvasGestures, isViewportChange } from "./gestures";

const scene = { elements: [{ id: "a" }] as readonly unknown[], files: {}, scrollX: 0, scrollY: 0, zoom: 1 };

test("device pixels snap the css box onto the backing store", () => {
  expect(devicePixels(100.4, 2)).toBe(100);
  expect(devicePixels(100.6, 2)).toBe(100);
  expect(devicePixels(100, 2)).toBe(100);
  expect(devicePixels(10.9, 1)).toBe(10);
  expect(devicePixels(Number.NaN, 2)).toBe(0);
  expect(devicePixels(40, 0)).toBe(0);
});

test("viewport change is scroll or zoom with the same elements and files", () => {
  expect(isViewportChange(null, scene)).toBe(false);
  expect(isViewportChange(scene, { ...scene, scrollX: 12 })).toBe(true);
  expect(isViewportChange(scene, { ...scene, scrollY: -4 })).toBe(true);
  expect(isViewportChange(scene, { ...scene, zoom: 1.2 })).toBe(true);
  expect(isViewportChange(scene, scene)).toBe(false);
  expect(isViewportChange(scene, { ...scene, elements: [{ id: "a" }] })).toBe(false);
  expect(isViewportChange(scene, { ...scene, files: {}, scrollX: 3 })).toBe(false);
});

type WheelFn = (e: {
  target: { closest: (sel: string) => unknown };
  preventDefault: () => void;
  stopPropagation: () => void;
}) => void;

test("a pinch drops the wheel; a canvas pan cancels page scroll", () => {
  class Element { closest(_sel: string): unknown { return null; } }
  vi.stubGlobal("Element", Element);
  const handlers = new Map<string, WheelFn | (() => void)>();
  vi.stubGlobal("window", {
    addEventListener: (type: string, fn: WheelFn | (() => void)) => { handlers.set(type, fn); },
  });
  installCanvasGestures();
  const canvas = new Element();
  canvas.closest = (sel: string) => (sel === "[data-canvas-host]" ? {} : null);
  const aside = new Element();
  const wheel = handlers.get("wheel") as WheelFn;
  const start = handlers.get("gesturestart") as () => void;
  const end = handlers.get("gestureend") as () => void;

  const pan = { target: canvas, preventDefault: vi.fn(), stopPropagation: vi.fn() };
  wheel(pan);
  expect(pan.preventDefault).toHaveBeenCalledOnce();
  expect(pan.stopPropagation).not.toHaveBeenCalled();

  const list = { target: aside, preventDefault: vi.fn(), stopPropagation: vi.fn() };
  wheel(list);
  expect(list.preventDefault).not.toHaveBeenCalled();

  start();
  const pinch = { target: canvas, preventDefault: vi.fn(), stopPropagation: vi.fn() };
  wheel(pinch);
  expect(pinch.preventDefault).toHaveBeenCalledOnce();
  expect(pinch.stopPropagation).toHaveBeenCalledOnce();
  end();
  const after = { target: canvas, preventDefault: vi.fn(), stopPropagation: vi.fn() };
  wheel(after);
  expect(after.stopPropagation).not.toHaveBeenCalled();
});

afterEach(() => vi.unstubAllGlobals());
