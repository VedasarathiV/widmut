# Widmut: project instructions

Widmut is a native SwiftUI Mac maintenance and storage review app. It is GPL-3.0. Keep the app read-first, conservative, and clear about which bytes an action may affect.

## Project shape

* `Sources/Widmut/Engine` starts Mole and parses its reports. `Sources/Widmut/Features` contains the screens and feature stores; shared state lives in `AppModel`.
* `Sources/UAF` is the small Objective-C bridge used by the app.
* `Vendor/engine` is the bundled Mole engine. Do not edit it in place; update it as a complete upstream version and retain its license.
* The package targets macOS 15+. Release builds contain arm64 and x86_64 slices. Apple Intelligence explanations are optional and available only on supported macOS 26+ systems.

## Build and tests

* Use Swift Package Manager: `swift build`, `swift test --no-parallel`, and `scripts/bundle.sh`. Do not add dependencies without recording why.
* Tests use Swift Testing (`import Testing`), not XCTest. Keep `@ViewState` for SwiftUI state; the current toolchain’s `@State` macro plugin is unavailable in this project setup.
* `scripts/bundle.sh` creates an ad hoc signed local `build/Widmut.app`. `scripts/release.sh` creates and notarizes distribution assets when valid credentials are configured; it does not publish them.
* CI is in `.github/workflows/ci.yml`. `scripts/release-check.sh` checks app metadata, required bundled components, signature, and universal architecture.

## Safety

* Never run real destructive Mole actions while testing: no clean, uninstall, purge, slim, optimize, installer, Touch ID changes, remove, or update. Use dry-run or read-only commands only.
* In the running app, do not activate destructive controls or confirm a Mole prompt. Do not remove user files, applications, models, containers, or images during testing.
* Do not write the owner’s Mole config/state (`~/.config/mole`, `~/.cache/mole`, `~/Library/Logs/mole`). Tests should use temporary directories.
* The Privacy screen changes real per-user macOS preferences. Do not press Apply or Undo in the owner’s app. Tests must use `PrivacyStore(folder:)` with a temporary folder and must not write `~/Library/Application Support/Widmut/privacy-journal.json`.
* Quit Widmut after app testing and check that no Widmut-started engine process was left running.

## Screenshots and visual checks

`build/Widmut.app/Contents/MacOS/Widmut -startPage <page> -snapshot <file.png> [-snapshotDelay 12] [-snapshotSize 1080x700]` draws the selected page and quits. Available page names include `overview`, `cleanup`, `uninstall`, `optimize`, `storage`, `models`, `privacy`, `activity`, and `settings`.

Review all affected states at normal and narrow window sizes. Respect Reduce Motion and verify that no repeated animation continuously redraws a large background or raises idle CPU. Do not claim a visual check unless a screenshot was inspected.

## Releases

Set `WIDMUT_SIGNING_IDENTITY` to a Developer ID Application identity and `WIDMUT_NOTARY_PROFILE` to a `notarytool` Keychain profile, then run `scripts/release.sh`. The script produces `Widmut.dmg`, `Widmut.zip`, and `appcast.xml`; it does not create a GitHub release. Publish all three together under tag `v<contents of VERSION>`.

Sparkle’s EdDSA private key must be available in the login Keychain for `scripts/appcast.sh`. Keep a secure offline backup of the private key; never commit or print it. The public key is embedded by `scripts/bundle.sh`. Every published update needs the exact matching ZIP and appcast entry.

## Performance

Long-running scans belong to the app model, not to a screen’s view task. Reuse cached results when they are fresh, and keep scan parsing off the main thread where practical. Avoid animations that redraw large areas continuously.
