// Rename input: the stem is editable, the suffix is not. Returns the full new name, null when unchanged, or an error to show inline.
export function renameName(path: string, label: string, input: string): { name: string } | { error: string } | null {
  const suffix = path.endsWith(".excalidraw.md") ? ".excalidraw.md" : path.slice(path.lastIndexOf("."));
  const stem = label.endsWith(suffix) ? label.slice(0, -suffix.length) : label;
  const t = input.trim();
  if (!t) return { error: "Enter a name" };
  if (t.includes("/") || t.includes("\\")) return { error: "Names can't contain / or \\" };
  const name = t.endsWith(suffix) ? t : t + suffix;
  if (new TextEncoder().encode(name).length > 240) return { error: "That name is too long" }; // store.zig's limit, in bytes
  return t === stem ? null : { name };
}
export const stemOf = (path: string, label: string) => { const s = path.endsWith(".excalidraw.md") ? ".excalidraw.md" : path.slice(path.lastIndexOf(".")); return label.endsWith(s) ? label.slice(0, -s.length) : label; };
