// WKWebView under NanoUI has no file panel, no downloads and no window.open. Route those three through the native
// bridge at the prototypes, where Excalidraw and browser-fs-access reach them. Without window.nanoui nothing changes.
import { bridge } from "./generated/bridge";

const MIME: Record<string, string> = {
  "image/png": "png", "image/jpeg": "jpg,jpeg", "image/gif": "gif", "image/webp": "webp", "image/svg+xml": "svg",
  "image/bmp": "bmp", "image/x-icon": "ico", "image/avif": "avif", "application/json": "json",
  "application/vnd.excalidraw+json": "excalidraw", "application/vnd.excalidrawlib+json": "excalidrawlib",
};
const ANY_IMAGE = "png,jpg,jpeg,gif,webp,svg,bmp,ico,avif";

/** `accept` ("image/*,.png") to bare extensions for the open dialog; empty means any file. */
export function acceptExts(accept: string): string[] {
  const out = new Set<string>();
  for (const raw of accept.split(",")) {
    const t = raw.trim().toLowerCase();
    if (t === "*/*") return [];
    const list = t.startsWith(".") ? t.slice(1) : t === "image/*" ? ANY_IMAGE : MIME[t];
    for (const e of list?.split(",") ?? []) if (/^[a-z0-9]+$/.test(e)) out.add(e);
  }
  return [...out];
}

export function mimeOf(name: string): string {
  const ext = name.split(".").pop()!.toLowerCase();
  return Object.entries(MIME).find(([, e]) => e.split(",").includes(ext))?.[0] ?? "application/octet-stream";
}

/** The Save as… suggestion: the open file's name (the window title), always ending in .excalidraw. */
export const baseName = (title: string): string => title.trim().replace(/\.(excalidraw\.md|excalidraw|json|md)$/i, "") || "Untitled";
export const saveName = (title: string): string => `${baseName(title)}.excalidraw`;

const token = () => location.hash.slice(1).replace(/^token=/, "");
const call = (path: string, init: RequestInit = {}) =>
  fetch(path, { ...init, headers: { ...init.headers, "X-Nanodraw": "1", Authorization: `Bearer ${token()}` } });
const fail = (what: string, e: unknown) => { console.error(what, e); bridge.notify(`${what}. Try again.`); };

async function save(href: string, name: string): Promise<void> {
  try {
    const bytes = await (await fetch(href)).arrayBuffer();
    const r = await call("/xfer/save", { method: "PUT", body: bytes });
    if (!r.ok) throw new Error(await r.text());
    await bridge.saveFile(name);
  } catch (e) { fail("Couldn't save the file", e); }
}

async function pick(input: HTMLInputElement): Promise<void> {
  try {
    const name = await bridge.pickFile(acceptExts(input.accept));
    if (!name) { input.dispatchEvent(new Event("cancel")); window.dispatchEvent(new Event("focus")); return; } // focus is what Excalidraw's file tool waits on
    const r = await call("/xfer/pick");
    if (!r.ok) throw new Error(await r.text());
    const dt = new DataTransfer();
    dt.items.add(new File([await r.blob()], name, { type: mimeOf(name) }));
    input.files = dt.files;
    input.dispatchEvent(new Event("change", { bubbles: true }));
  } catch (e) { fail("Couldn't open the file", e); window.dispatchEvent(new Event("focus")); }
}

const open = (url: string) => { if (/^(https?:\/\/|mailto:)/i.test(url)) bridge.openUrl(url).catch((e) => fail("Couldn't open the link", e)); };
const isSave = (a: HTMLAnchorElement) => a.hasAttribute("download") && /^(blob|data):/i.test(a.href);
const isPick = (i: HTMLInputElement) => i.type === "file" && !i.webkitdirectory;

export function installNative(): void {
  if (!(globalThis as { nanoui?: unknown }).nanoui) return;
  const aClick = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function () { if (isSave(this)) void save(this.href, this.download || "Untitled"); else aClick.call(this); };
  const iClick = HTMLInputElement.prototype.click;
  HTMLInputElement.prototype.click = function () { if (isPick(this)) void pick(this); else iClick.call(this); };
  window.open = (url) => { if (url) open(String(url)); return null; };
  // Real (attached) elements; detached programmatic clicks never reach the document.
  document.addEventListener("click", (e) => {
    const t = e.target as Element | null;
    const a = t?.closest?.("a"), i = t instanceof HTMLInputElement ? t : null;
    if (a && isSave(a)) { e.preventDefault(); void save(a.href, a.download || "Untitled"); }
    else if (a && a.target === "_blank") { e.preventDefault(); open(a.href); }
    else if (i && isPick(i)) { e.preventDefault(); void pick(i); }
  }, true);
}
