import { CaptureUpdateAction, exportToBlob, FONT_FAMILY, restore, serializeAsJSON } from "@excalidraw/excalidraw";
import type { ExcalidrawImperativeAPI } from "@excalidraw/excalidraw/types";
import { bridge, type CanvasRequest } from "./generated/bridge";
import { resolvePatch } from "./patch";
import { isViewportChange } from "./gestures";
import { saveName } from "./native";
import { fitShot } from "./shot";
import { getDrawStyle, getGrid, getTheme, setGrid, subscribeDraw } from "./theme";

type Snapshot = { readonly doc: number; readonly bytes: string; readonly count: number; readonly dirty: boolean };

const SAVE_DEBOUNCE_MS = 700;
const VIEWPORT_SAVE_DEBOUNCE_MS = 2000;
const RETRY_MS = 5000;

let api: ExcalidrawImperativeAPI | null = null;
let doc: number | null = null; // the DocId the canvas is showing
let lastSaved = ""; // bytes last accepted by Zig for `doc`
let chain: Promise<void> = Promise.resolve();
let queue: Promise<void> = Promise.resolve();
let debounce: ReturnType<typeof setTimeout> | undefined;
let retry: ReturnType<typeof setTimeout> | undefined;

// Zig puts the token in the page URL hash; accept "#<token>" or "#token=<token>".
const token = () => location.hash.slice(1).replace(/^token=/, "");
const call = (path: string, init: RequestInit = {}) =>
  fetch(path, {
    ...init,
    headers: { ...init.headers, "X-Nanodraw": "1", Authorization: `Bearer ${token()}` },
  });

// Autosave indicator for the sidebar; Cmd+S goes through putDoc too.
export type Status = { s: "idle" | "saving" | "failed" } | { s: "saved"; at: number };
let status: Status = { s: "idle" };
const subs = new Set<() => void>();
const setStatus = (s: Status) => { status = s; subs.forEach((f) => f()); };
export const getStatus = () => status;
// Count of agent-applied changes, for the sidebar's "Agent edited" pulse.
let agentEdits = 0;
export const getAgentEdits = () => agentEdits;
export const subscribe = (f: () => void) => (subs.add(f), () => { subs.delete(f); });

export const uiOptions = { canvasActions: { loadScene: false, saveToActiveFile: false } };

export function attach(a: ExcalidrawImperativeAPI): void {
  api = a;
  applyDrawingPrefs();
  bridge.canvasReady();
}

// New shapes only. Clean is Helvetica with straight lines; the grid follows the app setting.
function applyDrawingPrefs(): void {
  if (!api) return;
  const clean = getDrawStyle() === "clean";
  api.updateScene({
    appState: {
      currentItemFontFamily: clean ? FONT_FAMILY.Helvetica : FONT_FAMILY.Excalifont,
      currentItemRoughness: clean ? 0 : 1,
      gridModeEnabled: getGrid(),
    },
    captureUpdate: CaptureUpdateAction.NEVER,
  });
}
subscribeDraw(applyDrawingPrefs);

type Viewport = { elements: readonly unknown[]; files: object; scrollX: number; scrollY: number; zoom: number };
let seen: Viewport | null = null;

export function onChange(elements: readonly unknown[], appState: { scrollX: number; scrollY: number; zoom: { value: number } }, files: object): void {
  const next: Viewport = { elements, files, scrollX: appState.scrollX, scrollY: appState.scrollY, zoom: appState.zoom.value };
  const delay = isViewportChange(seen, next) ? VIEWPORT_SAVE_DEBOUNCE_MS : SAVE_DEBOUNCE_MS;
  seen = next;
  clearTimeout(debounce);
  debounce = setTimeout(() => {
    const s = takeSnapshot();
    if (s?.dirty) putDoc(s).catch(() => {}); // failure already armed the retry
  }, delay);
}

export function enqueue(req: CanvasRequest): void {
  queue = queue.then(() => run(req));
}

// The ONLY snapshot constructor: doc id and scene are read in one synchronous step.
function takeSnapshot(): Snapshot | null {
  if (!api || doc === null) return null;
  const elements = api.getSceneElements();
  // The grid is an app preference (applyDrawingPrefs re-applies it on load), so keep it out of the file and out of dirty checks.
  const bytes = serializeAsJSON(elements, { ...api.getAppState(), gridModeEnabled: false }, api.getFiles(), "local");
  return { doc, bytes, count: elements.length, dirty: bytes !== lastSaved };
}

// The ONLY writer: one PUT in flight, in snapshot order.
function putDoc(s: Snapshot, force = false): Promise<void> {
  if (!force && !s.dirty) return Promise.resolve();
  chain = chain.catch(() => {}).then(async () => {
    setStatus({ s: "saving" });
    try {
      const r = await call(`/doc/${s.doc}`, { method: "PUT", body: s.bytes, headers: { "X-Element-Count": String(s.count) } });
      if (!r.ok) throw new Error(`save failed: ${r.status} ${await r.text()}`);
      if (doc === s.doc) lastSaved = s.bytes;
      setStatus({ s: "saved", at: Date.now() });
    } catch (e) {
      setStatus({ s: "failed" });
      clearTimeout(retry);
      retry = setTimeout(() => { const n = takeSnapshot(); if (n) putDoc(n).catch(() => {}); }, RETRY_MS);
      throw e;
    }
  });
  return chain;
}

// Logs can pass the bridge's 16 KiB cap, so they come over loopback. WebKit may refuse a clipboard write after an
// await (the click's user activation is spent); then Zig reads the logs and writes the clipboard natively.
export async function copyLogs(): Promise<void> {
  try {
    try {
      const r = await call("/logs");
      if (!r.ok) throw new Error(`logs: ${r.status}`);
      await navigator.clipboard.writeText(await r.text());
    } catch {
      await bridge.copyLogs();
    }
    api?.setToast({ message: "Logs copied", duration: 2000 });
  } catch {
    api?.setToast({ message: "Couldn't copy logs", duration: 2000 });
  }
}

const flushNow = () => { const s = takeSnapshot(); return s ? putDoc(s, true) : Promise.resolve(); };

function bytesToBase64(bytes: Uint8Array): string {
  let bin = "";
  const step = 0x8000;
  for (let i = 0; i < bytes.length; i += step) bin += String.fromCharCode(...bytes.subarray(i, i + step));
  return btoa(bin);
}

// PNG: WKWebView's canvas encoder rejects image/webp (toBlob returns null or image/png), and MCP clients drop WebP.
async function scenePng(api: ExcalidrawImperativeAPI): Promise<string> {
  const elements = api.getSceneElements();
  if (elements.length === 0) throw new Error("scene is empty");
  const blob = await exportToBlob({
    elements,
    appState: { ...api.getAppState(), exportBackground: true, exportWithDarkMode: getTheme() === "dark" },
    files: api.getFiles(),
    mimeType: "image/png",
    getDimensions: fitShot,
  });
  if (blob.type && blob.type !== "image/png") throw new Error(`screenshot mime ${blob.type}`);
  return bytesToBase64(new Uint8Array(await blob.arrayBuffer()));
}

addEventListener("keydown", (e) => {
  if ((e.metaKey || e.ctrlKey) && e.code === "Quote" && !e.shiftKey && !e.altKey) { e.preventDefault(); e.stopImmediatePropagation(); setGrid(!getGrid()); return; } // Excalidraw's own toggle would leave Settings out of step
  if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === "s") {
    e.preventDefault();
    if (e.shiftKey) { e.stopImmediatePropagation(); bridge.saveAsRequested(saveName(document.title)); return; } // capture: Excalidraw's own save-as must not also run
    if (doc === null) return; // nothing loaded, so nothing to claim as saved
    flushNow().then(
      () => api?.setToast({ message: "Saved", duration: 2000 }),
      () => api?.setToast({ message: "Couldn't save. Trying again…", duration: 2000 }),
    );
  }
}, true);

// Excalidraw would swap a dropped drawing into the open file, and autosave would then overwrite that file.
addEventListener("drop", (e) => {
  if (![...(e.dataTransfer?.files ?? [])].some((f) => /\.(excalidraw|excalidraw\.md|json)$/i.test(f.name))) return;
  e.preventDefault();
  e.stopImmediatePropagation();
  api?.setToast({ message: "To open a drawing, use Open file", duration: 3000 });
}, true);

const getRpc = async (rid: number) => {
  const r = await call(`/rpc/${rid}`);
  if (!r.ok) throw new Error(`rpc ${rid}: ${r.status}`);
  return r.text();
};
const putRpc = async (rid: number, body: string) => {
  const r = await call(`/rpc/${rid}`, { method: "PUT", body });
  if (!r.ok) throw new Error(`rpc ${rid}: ${r.status}`);
};

async function load(id: number) {
  if (!api) throw new Error("canvas not attached");
  const r = await call(`/doc/${id}`);
  const text = await r.text();
  if (!r.ok) throw new Error(text.trim() || "the file couldn't be read");
  let json: unknown = null;
  try { json = text.trim() ? JSON.parse(text) : null; } catch { /* reported below */ }
  if (text.trim() && !(json && Array.isArray((json as { elements?: unknown }).elements))) throw new Error("this isn't a valid Excalidraw drawing");
  const data = restore(json as Parameters<typeof restore>[0], null, null);
  // Flush the previous doc before the swap; a failure aborts the load. Repeat, since the user can draw during the PUT.
  for (let s = takeSnapshot(); s?.dirty; s = takeSnapshot()) {
    try { await putDoc(s); } catch { throw new Error("the current drawing couldn't be saved, so it stayed open"); }
  }
  api.updateScene({ elements: data.elements, appState: { ...data.appState, theme: getTheme() }, // files carry their own theme; the app theme wins
    captureUpdate: CaptureUpdateAction.NEVER });
  api.addFiles(Object.values(data.files ?? {}));
  api.history.clear();
  applyDrawingPrefs(); // file appState must not replace the app's tool defaults
  doc = id;
  seen = null;
  clearTimeout(debounce);
  clearTimeout(retry); // a retry armed for the previous doc must not outlive it
  if (data.elements.length) api.scrollToContent(data.elements, { fitToViewport: true, maxZoom: 1, animate: false }); // the file keeps no scroll
  // Let React apply appState before we record the baseline. Not setTimeout: WebKit stretches timers to 1s in a hidden window.
  await new Promise((res) => { const c = new MessageChannel(); c.port1.onmessage = res; c.port2.postMessage(0); });
  lastSaved = takeSnapshot()!.bytes;
  setStatus({ s: "idle" });
}

async function run({ request_id: rid, op }: CanvasRequest) {
  let err: string | null = null;
  try {
    if (!api) throw new Error("canvas not attached");
    if ("load" in op) await load(op.load);
    else if ("flush" in op) {
      if (doc !== op.flush) throw new Error(`canvas is not showing doc ${op.flush}`);
      await flushNow();
    } else if ("apply" in op) {
      const patch = JSON.parse(await getRpc(rid)); // the only await; the read-modify-write below is one sync task
      const { elements, warnings } = resolvePatch(api.getSceneElementsIncludingDeleted(), patch);
      api.updateScene({ elements, captureUpdate: CaptureUpdateAction.IMMEDIATELY });
      if (warnings.length) console.warn("apply warnings", warnings);
      agentEdits++; subs.forEach((f) => f());
      await putRpc(rid, JSON.stringify(warnings.length ? { warnings } : {}));
    } else if ("get_scene" in op) {
      await putRpc(rid, serializeAsJSON(api.getSceneElements(), api.getAppState(), api.getFiles(), "local"));
    } else if ("screenshot" in op) {
      const png = await scenePng(api);
      await putRpc(rid, JSON.stringify({ png }));
    }
  } catch (e) {
    err = (e instanceof Error ? e.message : String(e)).slice(0, 1024);
  }
  bridge.canvasReply({ request_id: rid, err });
}

bridge.onCanvasRequest(enqueue);
