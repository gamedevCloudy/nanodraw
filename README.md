# Nanodraw

A small macOS desktop client for [Excalidraw](https://excalidraw.com): a file-history sidebar, the full Excalidraw canvas, auto-save, and an MCP server so AI agents can draw.

nanodraw is a small, lightweight native app ("nano") built on [NanoUI](https://github.com/justrach/nanoui), the Zig UI library.

## Install

```sh
brew tap gamedevCloudy/tools
brew install --cask nanodraw
```

The app is signed ad hoc, not notarized, so macOS may warn on first launch. Right-click the app and choose Open, or run:

```sh
xattr -dr com.apple.quarantine /Applications/Nanodraw.app
```

## MCP

Opening Nanodraw starts the MCP server on the same loopback port as the app (`127.0.0.1:7411`, or `EXCALIDRAW_WS_PORT`). Point a client at that URL:

```json
{ "mcpServers": { "nanodraw": { "type": "http", "url": "http://127.0.0.1:7411/mcp" } } }
```

A client that only speaks stdio can still spawn the bridge. It does not open a second window; it forwards to the running app:

```sh
claude mcp add nanodraw -- /Applications/Nanodraw.app/Contents/MacOS/Nanodraw --mcp
```

From a dev build the bridge is `zig-out/bin/nanodraw --mcp`. Tools: `add_elements`, `apply_scene`, `get_scene`, `screenshot` (PNG), `save_scene`, `open_file`, `create_file`. The app has to be open for a tool to draw. `tools/list` on the stdio bridge still answers when the app is closed.

## Develop

Needs Zig 0.17 and Bun (the webview bundle). See `SRS.md` and `DESIGN.md`.

```sh
zig build test                    # Zig tests
zig build                         # builds the web bundle and the app
./scripts/smoke.sh                # end-to-end check of the built app, hidden window
./scripts/bundle.sh               # zig-out/Nanodraw.app
./scripts/package.sh              # zig-out/Nanodraw-macos-arm64.dmg
```

Pushing a tag `vX.Y.Z` that matches `build.zig.zon` runs `.github/workflows/release.yml` and attaches that dmg to the GitHub release. `brew upgrade --cask nanodraw` installs it from `gamedevCloudy/tools`.

Drafts and history live in `~/Library/Application Support/nanodraw`.

Logs live in `~/Library/Application Support/nanodraw/logs` (`app.log` for this session, `app.prev.log` for the one before). To report a bug, choose **Copy logs** in the canvas menu or on the sidebar's error banner, then paste.

## Credits

Icon: abstract shape by Wilson Joseph from [Noun Project](https://thenounproject.com/browse/icons/term/abstract-shape/) (CC BY 3.0), modified.
