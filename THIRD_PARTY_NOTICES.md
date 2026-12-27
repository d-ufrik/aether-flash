# Third-Party Notices

Aether Flash builds on and integrates the following open-source projects. Neither Splash nor Pi source code is vendored in this repository; both are fetched from pinned upstream commits with checksum verification during build and CI/CD.

| Component | Upstream Repository | License | How Used |
|---|---|---|---|
| **Splash (M3+)** | `https://github.com/incoai/splash` | Upstream license (see repo) | Bundled inference runtime for Apple M3/M4+ (`splash-m3-plus`) |
| **Splash (M1/M2 port)** | `https://github.com/paperniuk/splash` | Upstream license (see repo) | Bundled inference runtime for Apple M1/M2 (`splash-m1-m2`) |
| **Pi Coding Agent** | `https://github.com/earendil-works/pi` | MIT (`LICENSE.pi` bundled at build time) | Patched and bundled as **Aether Pi** via `agents/pi/build-pi.sh` |
| **Node.js** | `https://nodejs.org` | MIT (`LICENSE.node` bundled at build time) | Pinned arm64 runtime for bundled Aether Pi |
| **wterm** | `https://github.com/vercel-labs/wterm` (`@wterm/core`, `@wterm/dom`) | MIT | Embedded WebAssembly terminal inside `Aether Flash.app` |
| **Sparkle 2** | `https://github.com/sparkle-project/Sparkle` | MIT | Signed Ed25519 macOS app auto-updates |
| **fd** | `https://github.com/sharkdp/fd` | MIT / Apache-2.0 | Fast file search helper bundled for Aether Pi |
