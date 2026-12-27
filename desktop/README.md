# macOS desktop workspace

Native macOS menu bar application (`AetherFlashApp`, bundle ID `ai.aether.flash`)
implemented as a zero-dependency Swift 5.9 package (`Package.swift`). Supervises
`aether-flash-router` on `127.0.0.1:8281` (distinct from Aether Desktop's `8181`)
with isolated data (`~/Library/Application Support/Aether Flash`) and visible
model storage (`~/Aether Flash Models`).

Build locally: `swift build` (or via `../packaging/macos/build-flash.sh`).
The development shell opens a native dashboard window on launch; closing the
window leaves Flash in the menu bar, where **Open Flash Dashboard** reopens it.
The native window unlocks using the app's local credential after verifying its
owned router; a separate browser session still needs an admin key. Overview and
Usage were checked interactively in the local app build. The verified development
DMG has not yet been installed or tested as an installed app.
See [component map and UX](../docs/COMPONENTS_AND_UX.md).
