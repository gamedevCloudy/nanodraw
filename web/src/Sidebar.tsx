import { useEffect, useState, useSyncExternalStore } from "react";
import logo from "./assets/logo.svg";
import { copyLogs, getAgentEdits, getStatus, subscribe } from "./canvas";
import { getDrawStyle, getGrid, getTheme, getThemeMode, palette, setDrawStyle, setGrid, setThemeMode, subscribeDraw, subscribeTheme, type DrawStyle, type ThemeMode } from "./theme";
import { bridge, type ViewModel } from "./generated/bridge";

const ago = (t: number) => {
  const s = Math.max(0, Date.now() / 1000 - t);
  return s < 60 ? "just now" : s < 3600 ? `${Math.floor(s / 60)}m ago` : s < 86400 ? `${Math.floor(s / 3600)}h ago` : `${Math.floor(s / 86400)}d ago`;
};

type P = (typeof palette)["light"];
const btn = (C: P, off: boolean): React.CSSProperties => ({
  flex: 1, padding: "6px 0", border: 0, borderRadius: 6, font: "inherit", cursor: off ? "default" : "pointer",
  background: C.btn, color: C.text, opacity: off ? 0.45 : 1,
});
const icon = (C: P): React.CSSProperties => ({ border: 0, background: "none", color: C.muted, cursor: "pointer", padding: 4, display: "flex" });
const svg = { width: 16, height: 16, viewBox: "0 0 16 16", fill: "none", stroke: "currentColor", strokeWidth: 1.5, strokeLinecap: "round", strokeLinejoin: "round" } as const;
const KEY = "nanodraw.sidebar";
const wasCollapsed = () => { try { return localStorage.getItem(KEY) === "1"; } catch { return false; } };
const suffixOf = (path: string) => (path.endsWith(".excalidraw.md") ? ".excalidraw.md" : path.slice(path.lastIndexOf(".")));

function renameRow(path: string, label: string) {
  const suffix = suffixOf(path);
  const stem = label.endsWith(suffix) ? label.slice(0, -suffix.length) : label;
  const next = prompt("Rename", stem);
  if (next == null) return;
  const name = next.trim();
  if (!name || name.includes("/") || name.includes("\\")) return;
  bridge.renameFile(path, name.endsWith(suffix) ? name : name + suffix);
}

export function Sidebar() {
  const [vm, setVm] = useState<ViewModel | null>(null);
  const [dismissed, setDismissed] = useState<string | null>(null);
  useEffect(() => bridge.onViewModel((v) => { setVm(v); bridge.setTitle(v.title); }), []);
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
  const [appMenu, setAppMenu] = useState<{ x: number; y: number } | null>(null);
  const [ctx, setCtx] = useState<{ x: number; y: number; path: string; label: string } | null>(null);
  useEffect(() => {
    if (!appMenu && !ctx) return;
    const close = () => { setAppMenu(null); setCtx(null); };
    window.addEventListener("pointerdown", close);
    return () => window.removeEventListener("pointerdown", close);
  }, [appMenu, ctx]);
  const collapse = () => { setCollapsed(!collapsed); try { localStorage.setItem(KEY, collapsed ? "0" : "1"); } catch { /* not persisted */ } };
  useEffect(() => { dispatchEvent(new Event("resize")); }, [collapsed]); // Excalidraw re-measures on window resize
  const off = !vm?.enabled;
  const banner = vm?.banner && vm.banner !== dismissed ? vm.banner : null;
  return (
    <aside
      style={{ width: collapsed ? 44 : 240, overflow: "hidden", flex: "none", height: "100%", boxSizing: "border-box", background: C.bg, borderRight: `1px solid ${C.border}`, color: C.text, font: "13px system-ui", display: "flex", flexDirection: "column", padding: collapsed ? "12px 8px" : 12, gap: 8 }}>
      <div style={{ display: "flex", flexDirection: collapsed ? "column" : "row", alignItems: "center", gap: 6, color: C.muted, fontSize: 14, fontWeight: 600 }}>
        <img src={logo} width={20} height={20} alt="" style={{ filter: theme === "dark" ? "invert(0.9)" : "none" }} />
        {!collapsed && <span style={{ flex: 1 }}>Nanodraw</span>}
        <button aria-label="App menu" aria-expanded={!!appMenu} style={icon(C)} onPointerDown={(e) => e.stopPropagation()} onClick={(e) => { const r = e.currentTarget.getBoundingClientRect(); setAppMenu(appMenu ? null : { x: r.left, y: r.bottom + 4 }); setCtx(null); }}>
          <svg {...svg}><circle cx="3" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="8" cy="8" r="0.8" fill="currentColor" stroke="none" /><circle cx="13" cy="8" r="0.8" fill="currentColor" stroke="none" /></svg>
        </button>
        <button aria-label={collapsed ? "Expand sidebar" : "Collapse sidebar"} style={icon(C)} onClick={collapse}>
          <svg {...svg}><path d={collapsed ? "M6 3l5 5-5 5" : "M10 3L5 8l5 5"} /></svg>
        </button>
      </div>
      {!collapsed && <>
      <div style={{ display: "flex", gap: 8 }}>
        <button style={{ ...btn(C, off), background: C.accent, color: C.accentText }} disabled={off} onClick={() => bridge.newFile()}>New file</button>
        <button style={btn(C, off)} disabled={off} onClick={() => bridge.openFile()}>Open file</button>
      </div>
      <div style={{ height: 52, flex: "none", color: C.err, fontSize: 12, display: "flex", gap: 6, overflow: "hidden" }}>
        {banner && <><span style={{ flex: 1 }}>{banner}</span>
          <button onClick={() => copyLogs()} style={{ alignSelf: "flex-start", border: 0, padding: 0, background: "none", color: C.err, font: "inherit", textDecoration: "underline", cursor: "pointer", whiteSpace: "nowrap" }}>Copy logs</button>
          <button aria-label="Dismiss" onClick={() => setDismissed(banner)} style={{ border: 0, background: "none", color: C.err, cursor: "pointer" }}>×</button></>}
      </div>
      <div style={{ flex: 1, overflowY: "auto" }}>
        {vm && vm.sections.length === 0 && <div style={{ color: C.muted }}>No files yet</div>}
        {vm?.sections.map((s) => (
          <div key={s.header}>
            <div style={{ color: C.muted, margin: "8px 0 4px" }}>{s.header}</div>
            {s.rows.map((r) => (
              <button key={r.path} aria-label={r.label} onClick={() => bridge.openPath(r.path)}
                onContextMenu={(e) => { e.preventDefault(); setAppMenu(null); setCtx({ x: e.clientX, y: e.clientY, path: r.path, label: r.label }); }}
                style={{ display: "block", width: "100%", textAlign: "left", border: 0, borderRadius: 6, padding: "6px 8px", marginBottom: 2, font: "inherit", cursor: "pointer", background: r.active ? C.row : "transparent", color: r.active ? C.rowText : C.text }}>
                <div>{r.label}{r.dir && <span style={{ fontSize: 11, color: C.muted }}> · {r.dir}</span>}</div>
                <div style={{ fontSize: 11, color: C.muted }}>{ago(r.opened_at)}</div>
                {r.err && <div style={{ fontSize: 11, color: C.err }}>{r.err}</div>}
              </button>
            ))}
          </div>
        ))}
      </div>
      <div style={{ flex: "none", fontSize: 11, color: st.s === "failed" ? C.err : C.muted }}>
        {pulse && <span style={{ color: C.accent, marginRight: 6 }}>Agent edited</span>}
        {st.s === "saving" ? "Saving…" : st.s === "failed" ? "Couldn't save · retrying" : st.s === "saved" ? `Saved · ${ago(st.at / 1000)}` : ""}
      </div>
      </>}
      {collapsed && <>
        <div style={{ flex: 1 }} />
        <div title={st.s} style={{ alignSelf: "center", width: 6, height: 6, borderRadius: 3, background: st.s === "failed" ? C.err : C.muted, opacity: st.s === "idle" ? 0 : 1 }} />
      </>}
      {appMenu && <AppMenu C={C} x={appMenu.x} y={appMenu.y} mode={themeMode} style={style} grid={grid} />}
      {ctx && <div onPointerDown={(e) => e.stopPropagation()} style={{ position: "fixed", zIndex: 10000, left: ctx.x, top: ctx.y, background: C.bg, border: `1px solid ${C.border}`, borderRadius: 8, padding: 4, boxShadow: "0 8px 24px rgba(0,0,0,.18)" }}>
        <button style={{ ...btn(C, false), padding: "6px 12px" }} onClick={() => { const c = ctx; setCtx(null); renameRow(c.path, c.label); }}>Rename</button>
      </div>}
    </aside>
  );
}

const seg = (on: boolean, C: P): React.CSSProperties => ({
  flex: 1, padding: "4px 0", border: 0, borderRadius: 6, font: "inherit", cursor: "pointer",
  background: on ? C.accent : C.btn, color: on ? C.accentText : C.text,
});

function AppMenu({ C, x, y, mode, style, grid }: { C: P; x: number; y: number; mode: ThemeMode; style: DrawStyle; grid: boolean }) {
  const modes: ThemeMode[] = ["system", "light", "dark"];
  const styles: DrawStyle[] = ["clean", "hand"];
  return (
    <div role="menu" aria-label="Settings" onPointerDown={(e) => e.stopPropagation()} style={{ position: "fixed", zIndex: 10000, left: x, top: y, width: 196, padding: 8, borderRadius: 8, background: C.bg, color: C.text, border: `1px solid ${C.border}`, boxShadow: "0 8px 24px rgba(0,0,0,.18)", display: "flex", flexDirection: "column", gap: 6 }}>
      <div style={{ fontSize: 11, color: C.muted }}>Theme</div>
      <div style={{ display: "flex", gap: 4 }}>{modes.map((m) => <button key={m} style={seg(mode === m, C)} onClick={() => setThemeMode(m)}>{m[0].toUpperCase() + m.slice(1)}</button>)}</div>
      <div style={{ fontSize: 11, color: C.muted }}>New shapes</div>
      <div style={{ display: "flex", gap: 4 }}>{styles.map((s) => <button key={s} style={seg(style === s, C)} onClick={() => setDrawStyle(s)}>{s[0].toUpperCase() + s.slice(1)}</button>)}</div>
      <label style={{ display: "flex", alignItems: "center", gap: 6, fontSize: 13 }}>
        <input type="checkbox" checked={grid} onChange={(e) => setGrid(e.target.checked)} /> Grid
      </label>
    </div>
  );
}
