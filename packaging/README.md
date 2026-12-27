# Packaging workspace

- `macos/assets/AppIcon.icns` is the reused Flash icon asset. The PNG iconsets
  emitted by the old generator are rejected by `iconutil`, so the builder no
  longer depends on regenerating an icon. `macos/make-assets.swift` generates
  the `540×380` dark slate DMG background (`dmg-background.png`).
- `macos/build-flash.sh` checks both pinned Splash runtime archives in
  `engines/artifacts/` (or paths from `AETHER_FLASH_SPLASH_M1_ARCHIVE` and
  `AETHER_FLASH_SPLASH_M3_ARCHIVE`) and includes each complete engine/Python
  runtime in the app. Model weights remain separate. The archives are local
  build inputs ignored by Git; their expected SHA-256 values are in the script.
- `macos/build-flash.sh` builds and stages an isolated local `Aether Flash.app`
  (`ai.aether.flash`) under `macos/build/Aether Flash.app`. Pass `--dmg` to
  package the styled drag-to-Applications thin installer at
  `macos/build/Aether-Flash-<version>-arm64.dmg`. Bundled runtimes make the
  result substantially larger than the earlier thin development DMG.
  The current local bundled development app is approximately 893 MiB and the
  separately created bundled DMG approximately 394 MiB; further dependency
  trimming requires runtime evidence and must retain all needed packages.
- Never publishes or touches Aether Desktop (`Aether.app`).

Developer ID signing, notarization, and public release channels remain release
gates. See [BUILD_AND_RELEASE.md](../docs/BUILD_AND_RELEASE.md) and
[MODEL_DISTRIBUTION.md](../docs/MODEL_DISTRIBUTION.md).
