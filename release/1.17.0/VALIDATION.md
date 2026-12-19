# T-DuoBar 1.17.0 (46) validation

The regression suite — 470 tests, 6 hardware-dependent skips — runs on an Apple Silicon Mac with macOS 27.3 and passes. It covers the unlock security core (match-policy boundaries, keystroke plan and abort paths, credential-vault round-trip/tamper/missing key/stale flag, lock-session validation, the coordinator flow with a fake scanner, credentials and overlay), shortcut storage and matching, the encrypted face-sample store round-trip, overlay ownership in `FaceUnlockController`, and renders of all four settings pages at 900×660.

On the development Mac the installed release build was checked end to end: recording the sample from the Face Unlock page, saving the password, the tracker tab below the notch on the lock screen, the ⌥⌘U shortcut, and unlocking the Mac after a face match with the stored password typed into the login window. The camera starts only after the tab or the shortcut is used.

Packaging checks cover metadata (1.17.0 / 46), the arm64 executable slice, the ad-hoc signature and SHA-256.

Known limits: the build is ad-hoc signed, so camera, Accessibility, Input Monitoring and Keychain trust reset after every rebuild and must be granted again. On the lock screen macOS gives apps no key identity, so the shortcut falls back to the first key press after a pause; with Input Monitoring the exact combination works. Face Unlock is a convenience, not a replacement for Touch ID. Verified on Apple Silicon; Intel is not supported.
