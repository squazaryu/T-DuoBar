# T-DuoBar 1.15.2 (44) validation

## Nearby networks

Tests cover complete and malformed hotspot advertisements, selection of a scan result when names overlap, persistence and removal of manual labels, and all six localizations. Native light and dark previews use synthetic Wi-Fi and hotspot records. Live iPhone hotspot discovery and association remain unverified. Automatic recognition depends on the Wi-Fi scan data available from macOS. The app opens macOS Wi-Fi settings for Instant Hotspot.

## Regression and distribution

On Apple Silicon running macOS 27.3, 453 hosted tests passed and one opt-in capture was skipped. An existing Liquid Glass test failed during simulated display sleep and wake. The same test failed on a clean copy of the published 1.15.1 source. The separate hardware integration suite was excluded.

The Universal 2 DMG targets macOS 13. Packaging verification covers metadata, both executable slices, ad-hoc signature and SHA-256. Intel and macOS 13 are build targets.
