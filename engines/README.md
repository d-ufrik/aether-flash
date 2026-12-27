# Splash Inference Runtimes

Aether Flash bundles two pinned Splash runtimes at packaging time (not vendored in Git):
- `splash-m1-m2` (`1.9.1-m1`, commit `4d7c15be9d0fbc944912f175c8495c55a001997d`) from `https://github.com/paperniuk/splash`
- `splash-m3-plus` (`1.9.1`, commit `4250b8664936b2cfb21d556bea517c9dfe1961a8`) from `https://github.com/incoai/splash`

Run `./engines/build-splash.sh` (with `AETHER_FLASH_SPLASH_BASE_URL` for verified prebuilt tarballs, or `--from-source` to build from the pinned commits) before running `./packaging/macos/build-flash.sh --dmg`.
