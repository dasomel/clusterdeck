# Application icon

The icon is drawn in code so it can be regenerated and reviewed as a diff:

- `render-icon.swift` renders the 1024x1024 master with Core Graphics (macOS icon grid: 824 pt squircle in a
  1024 canvas). Concept: a deck of glass cards (Profiles) with a cluster node graph on the front card, on a deep
  indigo plate. Colours follow `design/design-tokens.json` (sky blue `#38BDF8`, status green `#4ADE80`).
- `icon.png` is a 512 px preview of the result.
- `../../scripts/gen-app-icon.sh` regenerates `icon.png` and the bundled
  `macos/ClusterDeckApp/Resources/AppIcon.icns` (via `iconutil`); `scripts/build-app.sh` copies the `.icns`
  into the `.app`.

The previous icon (a server-rack glyph on a full-bleed navy tile, exported from Figma) was replaced in 2026-12.
