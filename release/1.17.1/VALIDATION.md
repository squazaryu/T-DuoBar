# T-DuoBar 1.17.1 (47) validation

## Scan diagnostics

- On Apple Silicon with macOS 27.3, 474 tests passed and six hardware-dependent tests were skipped.
- Tests cover stage durations, interrupted scans, late events from a cancelled attempt and the distinction between a missing blink and too few usable frames after a blink.
- The lock-screen panel and the report card were rendered with simulated data. The user also tried the diagnostics in the previous local build. The packaged build was not tested with a live camera on the lock screen.

## DMG

- Inspected the mounted, read-only disk image. It contains the app, an Applications shortcut, the license and installation notes.
- Verified bundle version 1.17.1, build 47, architecture arm64 and macOS deployment target 14.0. The face landmark and SFace models are bundled.
- Verified the app and its nested code signatures, the disk image checksum and the SHA-256 in `SHA256SUMS`.
- The build is ad-hoc signed and has no Developer ID signature or Apple notarization. The comparison thresholds and the sign-in mechanism are unchanged.
