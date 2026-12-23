#!/bin/bash
# End-to-end smoke of the main flow on the real app, hidden window. Not wired into CI.
# Run: scripts/smoke.sh [binary]   (default zig-out/bin/nanodraw). Needs curl + python3; exit 0 = pass.
BIN=${1:-zig-out/bin/nanodraw}; HERE=$(cd "$(dirname "$0")" && pwd)
D=$(mktemp -d); LOG=$D/out.log
PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
NANODRAW_DATA_DIR=$D EXCALIDRAW_WS_PORT=$PORT "$BIN" --nanoui-eval="$(cat "$HERE/smoke.js")" >"$LOG" 2>&1 & P=$!
trap 'kill $P 2>/dev/null; wait $P 2>/dev/null; rm -rf "$D"' EXIT
die(){ echo "SMOKE FAIL: $*"; tail -20 "$D/logs/app.log" 2>/dev/null; tail -20 "$LOG"; exit 1; }
wait_for(){ for _ in $(seq 200); do grep -q "page: $1" "$LOG" && return; grep -q "page: PFAIL" "$LOG" && die "$(grep 'page: PFAIL' "$LOG")"; sleep .1; done; die "timeout waiting for ${2:-$1}"; }
nfiles(){ ls "$D/drafts" 2>/dev/null | wc -l | tr -d ' '; }
mcp(){ curl -s -m 10 -X POST "http://127.0.0.1:$PORT/mcp" -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' \
  -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":$2}}"; }
ok(){ python3 -c 'import sys,json;r=json.load(sys.stdin)["result"];t=r["content"][0]["text"];sys.exit(1 if r.get("isError") or "\"ok\":false" in t else 0)'; }
SECONDS=0
wait_for P1; [ "$(nfiles)" = 0 ] || die "opening wrote drafts: $(ls "$D/drafts")"
wait_for P2; [ "$(nfiles)" = 1 ] || die "expected 1 draft, got $(nfiles)"; grep -q "page: P2 1$" "$LOG" || die "expected 1 row: $(grep 'page: P2' "$LOG")"
wait_for P3; ls "$D/drafts" | grep -q renamed || die "file not renamed on disk: $(ls "$D/drafts")"
F=$(ls "$D/drafts"/*renamed* | head -1)
mcp add_elements '{"elements":[{"type":"rectangle","x":10,"y":10,"width":50,"height":40}]}' | ok || die "add_elements failed"
for _ in $(seq 20); do grep -q rectangle "$F" && break; sleep .1; done; grep -q rectangle "$F" || die "rectangle not on disk within 2s"
mcp get_scene '{}' | grep -q rectangle || die "get_scene lacks the rectangle"
mcp create_file "{\"path\":\"$D/second.excalidraw\"}" | ok || die "create_file failed"
mcp open_file "{\"path\":\"$F\"}" | ok || die "open_file back failed"
grep -q rectangle "$F" || die "first file lost its element"
mcp open_file "{\"path\":\"$D/missing.excalidraw\"}" | ok && die "open_file on missing path succeeded"
wait_for P4 "a sidebar banner after open_file on a missing path"; B=$(grep 'page: P4' "$LOG"); echo "$B" | grep -Eqi '[0-9]{3}|error' && die "banner has a code or error name: $B"
echo "SMOKE PASS (${SECONDS}s)"
