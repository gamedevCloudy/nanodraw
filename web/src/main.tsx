import { createRoot } from "react-dom/client";
import { Excalidraw, MainMenu } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";
import { bridge } from "./generated/bridge";
import { Sidebar } from "./Sidebar";
import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { attach, copyLogs, onChange, uiOptions } from "./canvas";
import { devicePixels, installCanvasGestures } from "./gestures";
import { baseName, installNative, saveName } from "./native";
import { canvasBg, getGrid, getTheme, readPref, subscribeDraw, subscribeTheme, writePref } from "./theme";

const page = window as { EXCALIDRAW_ASSET_PATH?: string };
page.EXCALIDRAW_ASSET_PATH = "/";
installCanvasGestures();
installNative();

function CanvasHost({ children }: { children: ReactNode }) {
  const outer = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState<{ w: number; h: number } | null>(null);
  useLayoutEffect(() => {
    const el = outer.current;
    if (!el) return;
    const apply = () => {
      const r = el.getBoundingClientRect();
      const dpr = window.devicePixelRatio || 1;
      const w = devicePixels(r.width, dpr);
      const h = devicePixels(r.height, dpr);
      setSize((prev) => (prev && prev.w === w && prev.h === h ? prev : { w, h }));
    };
    apply();
    const ro = new ResizeObserver(apply);
    ro.observe(el);
    window.addEventListener("resize", apply);
    return () => { ro.disconnect(); window.removeEventListener("resize", apply); };
  }, []);
  return (
    <div ref={outer} style={{ flex: 1, minWidth: 0, height: "100%", overflow: "hidden" }}>
      <div data-canvas-host="" style={size ? { width: size.w, height: size.h } : { width: "100%", height: "100%" }}>
        {children}
      </div>
    </div>
  );
}

const LIBRARY_KEY = "nanodraw.library";
const savedLibrary = () => { try { return JSON.parse(readPref(LIBRARY_KEY) ?? "[]"); } catch { return []; } };
const initialData = { libraryItems: savedLibrary() };

function App() {
  const grid = useSyncExternalStore(subscribeDraw, getGrid);
  const theme = useSyncExternalStore(subscribeTheme, getTheme);
  const [name, setName] = useState(() => baseName(document.title));
  useEffect(() => bridge.onViewModel((v) => setName(baseName(v.title))), []); // Excalidraw's export dialog suggests this
  useEffect(() => { document.body.style.background = canvasBg[theme]; }, [theme]);
  return (
    <div style={{ display: "flex", height: "100%" }}>
      <Sidebar />
      <CanvasHost>
        <Excalidraw autoFocus theme={theme} name={name} excalidrawAPI={attach} onChange={onChange} gridModeEnabled={grid} initialData={initialData} onLibraryChange={(items) => writePref(LIBRARY_KEY, JSON.stringify(items))} UIOptions={uiOptions}>
          <MainMenu>
            <MainMenu.Item shortcut="Cmd+Shift+S" icon={<svg width="20" height="20" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" strokeLinejoin="round"><path d="M4 4h9l3 3v9H4zM7 4v4h5V4M7 16v-5h6v5" /></svg>} onSelect={() => bridge.saveAsRequested(saveName(document.title))}>Save as…</MainMenu.Item>
            <MainMenu.Item icon={<svg width="20" height="20" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.25" strokeLinecap="round" strokeLinejoin="round"><path d="M7 7h8v9H7zM5 13V4h8" /></svg>} onSelect={() => copyLogs()}>Copy logs</MainMenu.Item>
            <MainMenu.DefaultItems.SaveAsImage />
            <MainMenu.DefaultItems.Help />
          </MainMenu>
        </Excalidraw>
      </CanvasHost>
    </div>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
