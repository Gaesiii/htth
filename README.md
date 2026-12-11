# HTTH Online iOS Bridge Dylib

Clean ARM64 iOS bridge dylib (`htth_ios.dylib`) compiled via GitHub Actions (`macos-14` / Xcode iOS SDK).

## Features
- Zero hardcoded secrets or credentials (reads `htth_tidb.json` from `NSBundle.mainBundle` at runtime).
- Automatic TiDB Serverless room discovery (`htth_autohost_status`) + Cloudflare Quick Tunnel `wss://` bridge via `NSURLSessionWebSocketTask`.
- `fishhook` symbol rebinding scoped strictly to `MH_EXECUTE` (`connect`, `getaddrinfo`, `mach_absolute_time`, `gettimeofday`, `pthread_cond_timedwait`, `nanosleep`).
- Default **2x game speed** + 60fps `GLKViewController`/`CADisplayLink` pacing.
- Draggable floating UIKit HUD pill with **Lock Map (`MAP`/`LOCK`)** and **Speed (`2x`/`1x`)** toggles.
