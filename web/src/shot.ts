const MAX_EDGE = 1920;
const MAX_SCALE = 2;

// Long side stays within 1920. Small scenes scale up to 2× so labels stay readable; large ones scale down.
export function fitShot(width: number, height: number): { width: number; height: number; scale: number } {
  const w = Math.max(width, 1);
  const h = Math.max(height, 1);
  const scale = Math.min(MAX_EDGE / w, MAX_EDGE / h, MAX_SCALE);
  return { width: Math.max(1, Math.round(w * scale)), height: Math.max(1, Math.round(h * scale)), scale };
}
