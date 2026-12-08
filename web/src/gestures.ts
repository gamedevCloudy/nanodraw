// WebKit pinch sends gesturechange and a ctrl-wheel. Excalidraw applies both.
// While a pinch is active, the wheel is dropped so only the absolute scale remains.

const HOST = "[data-canvas-host]";

// Integer CSS pixels. A half-pixel box makes the webview resample the canvas, which aliases strokes and text at every zoom.
export function devicePixels(css: number, dpr: number): number {
  if (!Number.isFinite(css) || css <= 0 || !(dpr > 0)) return 0;
  return Math.floor(Math.floor(css * dpr) / dpr);
}

type Viewport = { elements: readonly unknown[]; files: object; scrollX: number; scrollY: number; zoom: number };

// Pan and zoom keep the same element list and file map. Anything else saves on the short debounce.
export function isViewportChange(prev: Viewport | null, next: Viewport): boolean {
  if (!prev || prev.elements !== next.elements || prev.files !== next.files) return false;
  return prev.scrollX !== next.scrollX || prev.scrollY !== next.scrollY || prev.zoom !== next.zoom;
}

export function installCanvasGestures(): void {
  let pinching = false;
  const end = () => { pinching = false; };
  const listen = (type: string, fn: () => void) => window.addEventListener(type, fn, true);
  listen("gesturestart", () => { pinching = true; });
  listen("gestureend", end);
  listen("gesturecancel", end);
  window.addEventListener("wheel", (e) => {
    const overCanvas = e.target instanceof Element && !!e.target.closest(HOST);
    if (pinching) {
      e.preventDefault();
      e.stopPropagation();
      return;
    }
    if (overCanvas) e.preventDefault();
  }, { capture: true, passive: false });
}
