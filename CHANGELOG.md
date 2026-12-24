# Changelog

Versions follow [Semantic Versioning](https://semver.org). Before 1.0 a new minor version can change the API and the protocol.

## 0.1.0 (2026-12-23)

The first version.

- `ScreenHost` streams a display, a window or your own pictures to several viewers.
- `ScreenViewer` and `ScreenView` show them in SwiftUI on iOS and macOS.
- `FrameFlow` decides what to send, so that a slow connection costs pictures and sharpness instead of time.
- TLS with a shared key or a typed code, Bonjour discovery, your own messages both ways.
- `nearglass-bench` measures the delay.
