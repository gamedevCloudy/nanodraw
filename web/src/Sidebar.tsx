import { useCallback, useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore } from "react";
import "./sidebar.css";
import logo from "./assets/logo.svg";
import { copyLogs, getAgentEdits, getStatus, subscribe } from "./canvas";
import { getDrawStyle, getGrid, getTheme, getThemeMode, palette, setDrawStyle, setGrid, setThemeMode, subscribeDraw, subscribeTheme, type DrawStyle, type ThemeMode } from "./theme";
import { renameName, stemOf } from "./rename";
import { nameOf, readRemoved, recent, search, tagOf, writeRemoved } from "./files";
import { bridge, type Row, type ViewModel } from "./generated/bridge";

const ago = (t: number) => {
  const s = Math.max(0, Date.now() / 1000 - t);
  return s < 60 ? "just now" : s < 3600 ? `${Math.floor(s / 60)}m ago` : s < 86400 ? `${Math.floor(s / 3600)}h ago` : `${Math.floor(s / 86400)}d ago`;
};

type P = (typeof palette)["light"];
const svg = { width: 16, height: 16, viewBox: "0 0 16 16", fill: "none", stroke: "currentColor", strokeWidth: 1.5, strokeLinecap: "round", strokeLinejoin: "round" } as const;
const KEY = "nanodraw.sidebar";
const wasCollapsed = () => { try { return localStorage.getItem(KEY) === "1"; } catch { return false; } };
const when = (t: number) => (Date.now() / 1000 - t < 86400 ? ago(t) : new Date(t * 1000).toLocaleDateString([], { month: "short", day: "numeric", year: new Date(t * 1000).getFullYear() === new Date().getFullYear() ? undefined : "numeric" }));
// Excalidraw hears its shortcuts only while it has focus. A keyboard user (click detail 0) stays in the file list.
const focusCanvas = () => document.querySelector<HTMLElement>(".excalidraw-container, .excalidraw")?.focus();
type Ctx = { x: number; y: number; row: Row; opener: HTMLElement | null };

// Fixed popover: focus moves in, Escape closes and returns focus, position is clamped inside the window.
function Pop({ x, y, opener, onClose, children, ...rest }: { x: number; y: number; opener: HTMLElement | null; onClose: () => void; children: React.ReactNode } & React.HTMLAttributes<HTMLDivElement>) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const el = ref.current!, r = el.getBoundingClientRect();
    el.style.left = Math.max(4, Math.min(x, innerWidth - r.width - 4)) + "px";
    el.style.top = Math.max(4, Math.min(y, innerHeight - r.height - 4)) + "px";
    el.querySelector<HTMLElement>("button, input")?.focus();
  }, [x, y]);
  useEffect(() => {
    const k = (e: KeyboardEvent) => {
      const items = [...ref.current!.querySelectorAll<HTMLElement>("[role=menuitem]")], step = e.key === "ArrowDown" ? 1 : e.key === "ArrowUp" ? -1 : 0;
      if (step && items.length) { e.preventDefault(); e.stopPropagation(); items[(items.indexOf(document.activeElement as HTMLElement) + step + items.length) % items.length].focus(); }
      if (e.key === "Escape") { e.stopPropagation(); onClose(); opener?.focus(); } };
    window.addEventListener("keydown", k, true);
    return () => window.removeEventListener("keydown", k, true);
  }, [onClose, opener]);
  return <div ref={ref} className="sb-menu" onPointerDown={(e) => e.stopPropagation()} style={{ left: x, top: y }} {...rest}>{children}</div>;
}

function RenameInput({ path, label, done }: { path: string; label: string; done: (refocus: boolean, name?: string) => void }) {
  const [err, setErr] = useState("");
  const sent = useRef(false);
  const suffix = label.slice(stemOf(path, label).length).replace(/^\.excalidraw$/, "");
  const commit = (v: string, refocus: boolean) => {
    if (sent.current) return;
    const r = renameName(path, label, v);
    if (r && "error" in r) {
      if (refocus) return setErr(r.error);
      sent.current = true; // clicking away from a bad name drops it, or the field would never close
      return done(false);
    }
    sent.current = true;
    if (r) bridge.renameFile(path, r.name);
    done(refocus, r?.name);
  };
  return (
    <div className="sb-edit">
      <div style={{ display: "flex", alignItems: "center", gap: 2 }}>
        <input autoFocus aria-label="New name" aria-invalid={!!err} defaultValue={stemOf(path, label)} onFocus={(e) => e.currentTarget.select()}
          onBlur={(e) => commit(e.currentTarget.value, false)}
          onKeyDown={(e) => { e.stopPropagation(); if (e.nativeEvent.isComposing) return; if (e.key === "Enter") commit(e.currentTarget.value, true); else if (e.key === "Escape") { sent.current = true; done(true); } }}
          onKeyUp={(e) => e.stopPropagation()} />
        <span style={{ color: "var(--muted)", fontSize: 11, flex: "none", whiteSpace: "nowrap" }}>{suffix}</span>
      </div>
      {err && <div role="alert" style={{ color: "var(--err)", fontSize: 11, marginTop: 2 }}>{err}</div>}
    </div>
  );
}

export function Sidebar() {
  const [vm, setVm] = useState<ViewModel | null>(null);
  const [dismissed, setDismissed] = useState<string | null>(null);
  const pendRef = useRef<string | null>(null), pendT = useRef<number | undefined>(undefined), want = useRef<string | null>(null), lastActive = useRef<string | null>(null);
  const [pend, setPend] = useState<string | null>(null); // path (or "new") clicked and awaiting the next viewModel
  const settle = () => { clearTimeout(pendT.current); pendRef.current = null; setPend(null); };
  const begin = (k: string) => { if (pendRef.current === k) return false; clearTimeout(pendT.current); pendRef.current = k; setPend(k); pendT.current = window.setTimeout(settle, 3000); return true; }; // timeout: a lost reply must not wedge the list
  useEffect(() => bridge.onViewModel((v) => { settle(); setVm(v); bridge.setTitle(v.title); if (!v.banner) setDismissed(null); }), []);
  useEffect(() => { // after a rename the row's path changes: refocus it once it shows up; keep the active row visible
    const a = aside.current; if (!a) return;
    if (want.current) { const el = a.querySelector<HTMLElement>(`[data-open="${CSS.escape(want.current)}"]`); if (el) { el.focus(); want.current = null; } }
    const act = a.querySelector<HTMLElement>("[aria-current]");
    const p = act?.dataset.open ?? null;
    if (p !== lastActive.current) { lastActive.current = p; act?.scrollIntoView({ block: "nearest" }); }
  }, [vm]);
  const st = useSyncExternalStore(subscribe, getStatus);
  const edits = useSyncExternalStore(subscribe, getAgentEdits);
  const [pulse, setPulse] = useState(false);
  useEffect(() => { if (!edits) return; setPulse(true); const t = setTimeout(() => setPulse(false), 2000); return () => clearTimeout(t); }, [edits]);
  const [, tick] = useState(0);
  useEffect(() => { const t = setInterval(() => tick((n) => n + 1), 30000); return () => clearInterval(t); }, []);
  const theme = useSyncExternalStore(subscribeTheme, getTheme);
  const themeMode = useSyncExternalStore(subscribeTheme, getThemeMode);
  const style = useSyncExternalStore(subscribeDraw, getDrawStyle);
  const grid = useSyncExternalStore(subscribeDraw, getGrid);
  const C = palette[theme];
  const [collapsed, setCollapsed] = useState(wasCollapsed);
  const [appMenu, setAppMenu] = useState<{ x: number; y: number; opener: HTMLElement | null } | null>(null);
  const [ctx, setCtx] = useState<Ctx | null>(null);
  const [renaming, setRenaming] = useState<{ path: string; label: string } | null>(null);
  const aside = useRef<HTMLElement>(null);
  const [query, setQuery] = useState("");
  const [showAll, setShowAll] = useState(false);
  const [removed, setRemoved] = useState(readRemoved);
  const [cursor, setCursor] = useState<string | null>(null); // the one row Tab stops at; arrows move it
  const closeMenus = useCallback(() => { setAppMenu(null); setCtx(null); }, []);
  useEffect(() => {
    if (!appMenu && !ctx) return;
    window.addEventListener("pointerdown", closeMenus);
    return () => window.removeEventListener("pointerdown", closeMenus);
  }, [appMenu, ctx, closeMenus]);
  const setC = (c: boolean) => { setCollapsed(c); try { localStorage.setItem(KEY, c ? "1" : "0"); } catch { /* not persisted */ } };
  useEffect(() => { dispatchEvent(new Event("resize")); }, [collapsed]); // Excalidraw re-measures on window resize
  const endRename = (refocus: boolean, name?: string) => { // a blur means focus already went somewhere the user chose
    const p = renaming?.path;
    setRenaming(null);
    if (refocus && name && p) { want.current = p.slice(0, p.lastIndexOf("/") + 1) + name; setTimeout(() => { want.current = null; }, 3000); }
    else if (refocus) setTimeout(() => aside.current?.querySelector<HTMLElement>(`[data-open="${CSS.escape(p ?? "")}"]`)?.focus());
  };
  const off = !vm?.enabled;
  const all = vm?.sections.flatMap((s) => s.rows) ?? [];
  const q = query.trim();
  const rows = q ? search(all, q) : showAll ? all : recent(all, removed);
  const stop = (rows.find((r) => r.path === cursor) ?? rows.find((r) => r.active) ?? rows[0])?.path;
  const open = (r: Row, focus: boolean) => { if (r.active || begin(r.path)) bridge.openPath(r.path); setQuery(""); if (focus) focusCanvas(); };
  const remove = (r: Row) => { const next = { ...removed, [r.path]: r.opened_at }; setRemoved(next); writeRemoved(next); closeMenus(); };
  const banner = vm?.banner && vm.banner !== dismissed ? vm.banner : null;
  const problem = banner ?? (st.s === "failed" ? "Couldn't save. Trying again…" : null);
  const vars = { "--bg": C.bg, "--border": C.border, "--text": C.text, "--muted": C.muted, "--row": C.row, "--rowText": C.rowText, "--btn": C.btn, "--accent": C.accent, "--accentText": C.accentText, "--err": C.err } as React.CSSProperties;
  const startRename = (path: string, label: string) => { if (off) return; closeMenus(); setRenaming({ path, label }); };
  // Excalidraw has window-level shortcuts; keep plain keys typed in the sidebar away from the canvas. Cmd/Ctrl pass through.
  const onKey = (e: React.KeyboardEvent) => {
    if (e.metaKey || e.ctrlKey) return;
    const t = e.target as HTMLElement;
    if (t.dataset.open !== undefined && ["ArrowUp", "ArrowDown", "Home", "End"].includes(e.key)) {
      const rows = [...e.currentTarget.querySelectorAll<HTMLElement>("[data-open]")], i = rows.indexOf(t);
      rows[e.key === "Home" ? 0 : e.key === "End" ? rows.length - 1 : Math.max(0, Math.min(rows.length - 1, i + (e.key === "ArrowDown" ? 1 : -1)))]?.focus();
      e.preventDefault();
    }
    e.nativeEvent.stopPropagation();
  };
  return (
    <aside ref={aside} className="sb" onKeyDown={onKey} onKeyUp={(e) => { if (!e.metaKey && !e.ctrlKey) e.nativeEvent.stopPropagation(); }}
      style={{ ...vars, width: collapsed ? 44 : 240, overflow: "hidden", flex: "none", height: "100%", boxSizing: "border-box", background: C.bg, borderRight: `1px solid ${C.border}`, color: C.text, font: "13px system-ui", display: "flex", flexDirection: "column", padding: collapsed ? "12px 8px" : 12, gap: 8 }}>
      <div style={{ display: "flex", flexDirection: collapsed ? "column" : "row", alignItems: "center", gap: 6, color: C.muted, fontSize: 14, fontWeight: 600 }}>
        <img src={logo} width={20} height={20} alt="" style={{ filter: theme === "dark" ? "invert(0.9)" : "none" }} />
        {!collapsed && <span style={{ flex: 1 }}>Nanodraw</span>}
        <button className="sb-i" aria-label="Settings" title="Settings" aria-haspopup="dialog" aria-controls={appMenu ? "sb-settings" : undefined} aria-expanded={!!appMenu} onPointerDown={(e) => e.stopPropagation()} onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); setAppMenu(appMenu ? null : { x: collapsed ? r.right + 4 : r.left, y: collapsed ? r.top : r.bottom + 4, opener: e.currentTarget }); setCtx(null); }}>
          <svg {...svg}><circle cx="3" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="8" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="13" cy="8" r="0.8" fill="currentColor" stroke="none" /></svg>
        </button>
        <button className="sb-i" aria-label={collapsed ? "Expand sidebar" : "Collapse sidebar"} title={collapsed ? "Expand sidebar" : "Collapse sidebar"} onClick={() => setC(!collapsed)}>
          <svg {...svg}><path d={collapsed ? "M6 3l5 5-5 5" : "M10 3L5 8l5 5"} /></svg>
        </button>
      </div>
      {!collapsed && <>
      <div style={{ display: "flex", gap: 8 }}>
        <button className="sb-b pri" disabled={off} aria-busy={pend === "new" || undefined} onClick={() => { if (begin("new")) bridge.newFile(); setQuery(""); focusCanvas(); }}>New file</button>
        <button className="sb-b" disabled={off} onClick={() => bridge.openFile()}>Open file</button>
      </div>
      {!!all.length && <input className="sb-search" type="search" placeholder="Search files" aria-label="Search files" value={query} onChange={(e) => setQuery(e.currentTarget.value)}
        onKeyDown={(e) => {
          if (e.nativeEvent.isComposing) return;
          if (e.key === "Escape") setQuery("");
          else if (e.key === "Enter" && q && rows[0]) open(rows[0], true);
          else if (e.key === "ArrowDown") { e.preventDefault(); aside.current?.querySelector<HTMLElement>("[data-open]")?.focus(); }
        }} />}
      <div style={{ flex: 1, overflowY: "auto" }}>
        {vm?.enabled && vm.sections.length === 0 && <div style={{ color: C.muted }}><div style={{ color: C.text }}>No files yet</div><div style={{ fontSize: 12, marginTop: 2 }}>Draw on the canvas and it saves here on its own, or open an .excalidraw file.</div></div>}
        {!vm?.sections.length && !vm?.enabled && <div style={{ color: C.muted }}>Loading…</div>}
        {!!rows.length && <h2 className="sb-h">{q ? "Results" : showAll ? "All files" : "Recent"}</h2>}
        {rows.map((r) => (
          <div key={r.path} onFocus={() => setCursor(r.path)} className={"sb-row" + (r.active || pend === r.path ? " on" : "")}>
            {renaming?.path === r.path ? <RenameInput path={r.path} label={r.label} done={endRename} /> : <>
            <button className="sb-open" tabIndex={r.path === stop ? 0 : -1} data-open={r.path} title={r.path} aria-label={nameOf(r)} aria-current={r.active ? "true" : undefined} aria-busy={pend === r.path || undefined} disabled={off}
              onClick={(e) => open(r, !!e.detail)}
              onKeyDown={(e) => { if (e.key === "F2") { e.preventDefault(); startRename(r.path, r.label); } }}
              onContextMenu={(e) => { e.preventDefault(); if (off) return; setAppMenu(null); setCtx({ x: e.clientX, y: e.clientY, row: r, opener: e.currentTarget }); }}>
              <div className="sb-lbl">{nameOf(r)}</div>
              <div style={{ fontSize: 11, color: C.muted, marginTop: 1 }}>{[when(r.opened_at), r.dir, tagOf(r)].filter(Boolean).join(" · ")}</div>
              {r.err && <div style={{ fontSize: 11, color: C.err }}>{r.err}</div>}
            </button>
            <button className="sb-i sb-more" tabIndex={r.path === stop ? 0 : -1} aria-label={`Actions for ${nameOf(r)}`} aria-haspopup="menu" disabled={off} onPointerDown={(e) => e.stopPropagation()}
              onClick={(e) => { const b = e.currentTarget.getBoundingClientRect(); setAppMenu(null); setCtx({ x: b.left, y: b.bottom + 2, row: r, opener: e.currentTarget }); }}>
              <svg {...svg}><circle cx="3" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="8" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="13" cy="8" r="0.8" fill="currentColor" stroke="none" /></svg>
            </button></>}
          </div>
        ))}
        {q && !rows.length && <div style={{ color: C.muted, padding: "8px 0" }}>No files match “{q}”. Use Open file for one Nanodraw hasn't opened before.</div>}
        {!q && (showAll || rows.length < all.length) && <button className="sb-i sb-all" onClick={() => setShowAll(!showAll)}>{showAll ? "Show recent only" : `Show all ${all.length} files`}</button>}
      </div>
      {banner && <div role="alert" style={{ flex: "none", color: C.err, fontSize: 12 }}>
        <div style={{ overflowWrap: "anywhere", maxHeight: 96, overflowY: "auto" }}>{banner}</div>
        <div style={{ display: "flex", gap: 8, marginTop: 4 }}>
          <button className="sb-i warn" onClick={() => copyLogs()} style={{ textDecoration: "underline", padding: "2px 6px" }}>Copy logs</button>
          <button className="sb-i warn" aria-label="Dismiss" title="Dismiss" onClick={() => setDismissed(banner)}><svg {...svg}><path d="M4 4l8 8M12 4l-8 8" /></svg></button>
        </div>
      </div>}
      <div role="status" style={{ flex: "none", minHeight: 16, fontSize: 11, color: st.s === "failed" ? C.err : C.muted }}>
        {pulse && <span style={{ color: C.accent, marginRight: 6 }}>Agent edited</span>}
        {st.s === "failed" ? "Couldn't save · trying again…" : <span aria-hidden="true">{st.s === "saving" ? "Saving…" : st.s === "saved" ? `Saved · ${ago(st.at / 1000)}` : ""}</span>}
      </div>
      </>}
      {collapsed && <>
        <div style={{ flex: 1 }} />
        {problem && <button className="sb-i warn" aria-label={`${problem} Expand sidebar for details.`} title={problem} onClick={() => { setC(false); setTimeout(() => aside.current?.querySelector<HTMLElement>('[aria-label="Collapse sidebar"]')?.focus()); }} style={{ alignSelf: "center" }}>
          <svg {...svg}><path d="M8 2L1.5 13.5h13z" /><path d="M8 6.5v3.2M8 11.8v.1" /></svg>
        </button>}
      </>}
      {appMenu && <AppMenu x={appMenu.x} y={appMenu.y} opener={appMenu.opener} onClose={closeMenus} mode={themeMode} style={style} grid={grid} />}
      {ctx && <Pop x={ctx.x} y={ctx.y} opener={ctx.opener} onClose={closeMenus} role="menu" aria-label={`Actions for ${nameOf(ctx.row)}`}>
        <button role="menuitem" className="sb-mi" onClick={() => startRename(ctx.row.path, ctx.row.label)}>Rename</button>
        {!ctx.row.active && recent(all, removed).includes(ctx.row) && <button role="menuitem" className="sb-mi" title="Keeps the file. Search still finds it." onClick={() => remove(ctx.row)}>Remove from recent</button>}
        <button role="menuitem" className="sb-mi warn" onClick={() => { bridge.trashFile(ctx.row.path); closeMenus(); }}>Move to Trash</button>
      </Pop>}
    </aside>
  );
}

function AppMenu({ x, y, opener, onClose, mode, style, grid }: { x: number; y: number; opener: HTMLElement | null; onClose: () => void; mode: ThemeMode; style: DrawStyle; grid: boolean }) {
  const modes: ThemeMode[] = ["system", "light", "dark"];
  const styles: DrawStyle[] = ["clean", "hand"];
  return (
    <Pop x={x} y={y} opener={opener} onClose={onClose} role="dialog" id="sb-settings" aria-label="Settings" style={{ width: 196, padding: 8, display: "flex", flexDirection: "column", gap: 6 }}>
      <div style={{ fontSize: 11, color: "var(--muted)" }}>Theme</div>
      <div role="group" aria-label="Theme" style={{ display: "flex", gap: 4 }}>{modes.map((m) => <button key={m} className="sb-b seg" aria-pressed={mode === m} onClick={() => setThemeMode(m)}>{m[0].toUpperCase() + m.slice(1)}</button>)}</div>
      <div style={{ fontSize: 11, color: "var(--muted)" }}>New shapes</div>
      <div role="group" aria-label="New shapes" style={{ display: "flex", gap: 4 }}>{styles.map((s) => <button key={s} className="sb-b seg" aria-pressed={style === s} onClick={() => setDrawStyle(s)}>{s === "hand" ? "Hand-drawn" : "Clean"}</button>)}</div>
      <label style={{ display: "flex", alignItems: "center", gap: 6, fontSize: 13 }}>
        <input type="checkbox" style={{ accentColor: "var(--accent)" }} checked={grid} onChange={(e) => setGrid(e.target.checked)} /> Grid
      </label>
    </Pop>
  );
}
