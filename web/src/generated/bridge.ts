// Adapts NanoUI's generated client (window.nanoui, flat CanvasWire since tsgen rejects unions) to the
// CanvasRequest shape canvas.ts uses. Regenerate the raw client: nanodraw --nanoui-generate=<dir>.
export type CanvasOp = { load: number } | { flush: number } | { apply: {} } | { get_scene: {} } | { screenshot: {} };
export interface CanvasRequest { request_id: number; op: CanvasOp }
export interface CanvasReply { request_id: number; err: string | null }
export interface Row { path: string; label: string; active: boolean; err?: string | null; count: number; opened_at: number; dir?: string | null }
export interface Section { header: string; rows: Row[] }
export interface ViewModel { title: string; enabled: boolean; banner?: string | null; sections: Section[] }
export interface Bridge {
  onViewModel(cb: (v: ViewModel) => void): void;
  setTitle(title: string): void;
  newFile(): void;
  openFile(): void;
  openPath(path: string): void;
  renameFile(path: string, name: string): void;
  trashFile(path: string): void;
  copyLogs(): Promise<void>;
  onCanvasRequest(cb: (r: CanvasRequest) => void): void;
  canvasReply(r: CanvasReply): void;
  canvasReady(): void;
  saveAsRequested(name: string): void;
  /** Native save dialog for the bytes just PUT to /xfer/save. Resolves when the user finished or cancelled. */
  saveFile(name: string): Promise<void>;
  /** Native open dialog; resolves to the picked file's name, "" on cancel. The bytes come from GET /xfer/pick. */
  pickFile(exts: string[]): Promise<string>;
  /** Default browser or mail app; Zig refuses anything but http, https and mailto. */
  openUrl(url: string): Promise<void>;
  /** A native message for a failure the page cannot show itself. */
  notify(detail: string): void;
}

interface CanvasWire { request_id: number; op: "load" | "flush" | "apply" | "get_scene" | "screenshot"; doc?: number | null }
interface Nanoui { window: { setTitle(t: string): void }; log(...v: unknown[]): void; call(m: string, ...a: unknown[]): Promise<unknown>; on(e: string, f: (p: unknown) => void): () => void }

const nanoui = (globalThis as { nanoui?: Nanoui }).nanoui;
// Page errors go to Zig's stderr (no console without the inspector).
if (nanoui) {
  addEventListener("error", (e) => nanoui.log("page error:", e.message));
  addEventListener("unhandledrejection", (e) => nanoui.log("page rejection:", String(e.reason)));
}
const fire = (m: string, ...a: unknown[]) => { nanoui?.call(`Bridge.${m}`, ...a).catch((e) => nanoui.log(`bridge.${m} failed:`, String(e))); };

const unwire = ({ request_id, op, doc }: CanvasWire): CanvasRequest => ({
  request_id,
  op: op === "load" || op === "flush" ? ({ [op]: doc as number } as CanvasOp) : ({ [op]: {} } as CanvasOp),
});

// Without the runtime (vite build, unit tests) calls are no-ops.
export const bridge: Bridge = {
  onCanvasRequest: (cb) => { nanoui?.on("canvasRequest", (p) => cb(unwire(p as CanvasWire))); },
  canvasReply: (r) => fire("canvasReply", r),
  canvasReady: () => fire("canvasReady"),
  saveAsRequested: (name) => fire("saveAsRequested", name),
  saveFile: async (name) => { await nanoui?.call("Bridge.saveFile", name); },
  pickFile: async (exts) => String(await nanoui?.call("Bridge.pickFile", exts.join(",")) ?? ""),
  openUrl: async (url) => { await nanoui?.call("Bridge.openUrl", url); },
  notify: (d) => fire("notify", d),
  onViewModel: (cb) => { nanoui?.on("viewModel", (p) => cb(p as ViewModel)); },
  setTitle: (t) => { document.title = t; nanoui?.window.setTitle(t); }, // the native title does not reach document.title, which Save as… reads
  newFile: () => fire("newFile"),
  openFile: () => fire("openFile"),
  openPath: (p) => fire("openPath", p),
  renameFile: (p, name) => fire("renameFile", p, name),
  trashFile: (p) => fire("trashFile", p),
  copyLogs: async () => { await nanoui?.call("Bridge.copyLogs"); },
};
