# T-DuoBar 1.16.0 (45) validation

The regression suite uses an Apple Silicon Mac on macOS 27.3. It exercises the low-battery panel with a simulated 21% to 20% transition, its 10-second lifetime, keyboard focus, deferred presentation on display wake and menu independence. Light and dark previews use the production view with example readings.

Tests also cover Liquid Glass reopening after simulated display sleep and wake, retention of eight network changes, VPN disconnect alerts for a selected profile with the menu closed, and accessory charge-state parsing. A live CoreWLAN read returned a channel number, width and transmit rate. Live Mesh roaming, deliberate VPN disconnection and battery readings from a physical MX Master 4 were outside these checks.

The Universal 2 DMG targets macOS 13. Packaging checks cover metadata, both executable slices, ad-hoc signature and SHA-256. Intel and macOS 13 are build targets.
