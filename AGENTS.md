# AGENTS.md

## Shipping a stable update

`build.zig.zon` is the version. Tag that same version and push the tag. The release workflow publishes `Nanodraw-macos-arm64.dmg` and its sha256 on the GitHub release.

The cask in `gamedevCloudy/homebrew-tools` tracks that release. After the cask version matches the tag:

```sh
brew update
brew upgrade --cask nanodraw
```

Relaunch Nanodraw so the new binary is the one running.
