# SpaceMemory fork changelog

This log covers the personal experiments by [Daniele Antonio Ferrari](https://github.com/DanAntFerrari) on top of [olimeme’s macOS prototype](https://github.com/olimeme/SpaceMemory). [Scott Jenson’s Akademy talk](https://www.youtube.com/watch?v=V7AfAcQwLW0&t=1741s) explains the spatial desktop concept behind the original work.

## 2026-12-15 · Focus window recovery

- Recover a background window that moves out of its parked position without changing focus. Check visible positions against Accessibility and wait for motion to settle before intervening.
- Observe focus changes directly and keep the existing focus check at 1 Hz when subscribed, 5 Hz otherwise. Activation, workspace changes, display changes and wake also trigger checks.
- Run `Tests/Parking/run.sh` with SpaceMemory closed on one display from a terminal with Accessibility access. Leave the desktop idle during the check. The fixture moves its own windows.
- Launch with `-SpaceMemory.traceParking YES` for event diagnostics. Add `-SpaceMemory.observeOnly YES` to suppress automatic drift repairs. Neither option identifies the process that initiated a move.

## 2026-12-15 · Side card ordering

### Features

- **Widget in alto** keeps recognized messaging widgets first on their current edge, including after the inactivity timer expires. The available space still limits how many cards can appear at full size.
- **Raggruppa per titolo** groups documents across applications within the same display edge and activity tier. The first qualifying word in the title provides the group key. Matching ignores case, accents, common generic labels and tokens with fewer than four letters. For example, `2026_Orione_Proposta.pptx` and `Orione_Analisi.xlsx` match.
- Groups follow the most recent use of a member. Time alone never links two projects. Short project codes can be missed and unrelated titles can share a key.
- Both preferences start enabled and can be changed independently under **Schermi e anteprime**. Disabling both restores recency ordering within the active and inactive tiers.

[Implementation](https://github.com/DanAntFerrari/SpaceMemory/commit/14876157e68ff1f307ca4f7c39fa0e0647ad145c) · [Regression tests](https://github.com/DanAntFerrari/SpaceMemory/commit/b837c8d53692417030402668bc3d530f32e6a42e)

### Verification

The local release build passed. Tests covered all four ordering combinations, 2,400 mirrored layouts, 640 display profiles, 144 split placements and simulated delayed captures. A MacBook session parked 19 of 19 cards, including 16 PowerPoint windows. These checks cover ordering rules and placement. The usefulness of title matches still needs evaluation in daily work.

### Experiment retired

Interactive Overview was tried locally and removed before publication. This branch does not register its shortcut or replace the Mission Control gesture.

## 2026-12-15 · Display, focus and messaging

### Features

- [Adaptive cards](https://github.com/DanAntFerrari/SpaceMemory/commit/f2adf99) added separate built-in and external display profiles, side columns, micro icons and inactivity thresholds.
- Messaging widgets have separate count and rotating text controls for each app. Counts default to on and previews to off. Accessibility data varies by app. Teams recent activity can include read conversations. Preview text may be visible during screen sharing.
- Optional click-to-split reserves space for visible columns and reclaims it when they hide. If a third window cannot fit, the main window stays in place while the new companion replaces the previous one when possible.
- [Subdued headers](https://github.com/DanAntFerrari/SpaceMemory/commit/7ec8610) can be toggled separately from the four attenuation levels. Hover restores full contrast.

### Fixes

- Delayed captures can use a placeholder while focus mode parks the window. Additional checks recover missed windows and tolerate transient Accessibility failures.
- A capture retry now preserves the caller’s decision about repositioning the main window. [Upstream PR #2](https://github.com/olimeme/SpaceMemory/pull/2) isolates the one-line fix. A standalone reproduction of the timing issue is still pending.

### Verification and limits

PowerPoint was paired with ChatGPT and Finder in turn on a MacBook. Simulated pointer positions exercised both edges. At the tested resolution, the three applications could not fit simultaneously at their minimum sizes. A spontaneous focus change remains under investigation. Live message text and external display behavior have not been verified end to end.

## 2026-12-14 · Window dragging

- Fixed drag detection when a full-screen Dock overlay obscures the target window. [Upstream PR #1](https://github.com/olimeme/SpaceMemory/pull/1) contains the isolated change.

## Run the local checks

From the repository root on macOS with the Swift toolchain installed:

```sh
mkdir -p build
swiftc Sources/SpaceMemoryCore/Peripheral.swift Tests/Peripheral/main.swift -o build/checkPeripheral
build/checkPeripheral
zsh Tests/Split/run.sh
```
