import { createRoot } from "react-dom/client";
import { Excalidraw, MainMenu } from "@excalidraw/excalidraw";
import "@excalidraw/excalidraw/index.css";
import { bridge } from "./generated/bridge";
import { Sidebar } from "./Sidebar";
import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { attach, copyLogs, onChange, uiOptions } from "./canvas";
import { devicePixels, installCanvasGestures } from "./gestures";
import { canvasBg, getTheme, subscribeTheme } from "./theme";

const page = window as { EXCALIDRAW_ASSET_PATH?: string };
page.EXCALIDRAW_ASSET_PATH = "/";
installCanvasGestures();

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

function App() {
  const theme = useSyncExternalStore(subscribeTheme, getTheme);
  useEffect(() => { document.body.style.background = canvasBg[theme]; }, [theme]);
  return (
    <div style={{ display: "flex", height: "100%" }}>
      <Sidebar />
      <CanvasHost>
        <Excalidraw theme={theme} excalidrawAPI={attach} onChange={onChange} UIOptions={uiOptions}>
          <MainMenu>
            <MainMenu.Item onSelect={() => bridge.saveAsRequested()}>Save as…</MainMenu.Item>
            <MainMenu.Item onSelect={() => copyLogs()}>Copy logs</MainMenu.Item>
            <MainMenu.DefaultItems.SaveAsImage />
            <MainMenu.DefaultItems.Help />
          </MainMenu>
        </Excalidraw>
      </CanvasHost>
    </div>
  );
}

createRoot(document.getElementById("root")!).render(<App />);
