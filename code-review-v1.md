# PalmTalk Code Review (v1)

## Overall Impression

PalmTalk is a focused, well-scoped macOS utility (~1,400 lines total with zero third-party Swift dependencies). The engineering discipline around **safety and privacy** stands out:

- **Strong privacy posture:** On-device speech fails closed (`requiresOnDeviceRecognition = true`), Whisper streams WAV over `stdin` with no temporary audio/transcript files, no clipboard usage, `panel.sharingType = .none` hides drafts from screen sharing, and `setup-whisper.sh` enforces HTTPS + SHA-256 verification before moving the model into place.
- **Thoughtful automation guardrails:** Codex auto-send requires an empty `AXTextArea` beforehand and verifies PID, element, window, title, and exact text 250 ms later before sending Return; the terminal profile never synthesizes Return and strips control characters/newlines.
- **Clean device ownership & licensing:** `Sources/KeyRemapper.swift` preserves pre-existing mappings, checks for conflicts, and restores only its own F21 entries; upstream attribution in `Notices/` is thorough.

Below are the issues and improvements worth addressing, ordered by impact.

---

## High-Priority Issues

### 1. Main-thread stalls every 5 seconds from synchronous `hidutil` subprocesses
- **Where:** `Sources/Controller.swift` (lines 83–94), `Sources/KeyRemapper.swift` (lines 175–204)
- **Issue:** `refreshTimer` fires on `@MainActor` every 5 seconds and calls `mapping.verify()` (and on failure, `restore()` + `install()` + `verify()` + `restore()`—up to 4–5 calls). Each call invokes `KeyRemapper.readHidutil()`, which spawns `/usr/bin/hidutil` and blocks the main thread on `DispatchSemaphore.wait` for up to 2 seconds. Because both `HIDEngine` and `Radio` (`CBCentralManager`) run on the main run loop, any stall freezes UI, button events, and BLE audio packets.
- **Recommendation:** `KeyRemapper.writeMapping` already reads `UserKeyMapping` directly via `IOHIDEventSystemClientCreateSimpleClient` and `IOHIDServiceClientCopyProperty` (`Sources/KeyRemapper.swift`, lines 150–173). Filter services by `kIOHIDVendorIDKey` / `kIOHIDProductIDKey` through the same IOKit API in microseconds—eliminating `/usr/bin/hidutil` and the OpenStep plist regex parser entirely. At minimum, move `KeyRemapper` reads/writes off `@MainActor`.

### 2. Whisper subprocess: cancellation leak, pipe deadlock risk, and 148 MB re-hashing per utterance
- **Where:** `Sources/Recognition.swift` (lines 48–73, 83–114)
- **Issues:**
  1. **Uncancellable subprocess:** Pressing **Back** (or pausing/disconnecting) during Whisper transcription increments `generation` to ignore the callback, but never terminates the running `whisper-cli` process. Repeated discard/retry cycles can stack concurrent `whisper-cli` instances competing for CPU/GPU/RAM for up to 90 seconds.
  2. **Synchronous stdin write before reading stdout:** Writing up to ~1.92 MB (60 s @ 16 kHz PCM) to `input.fileHandleForWriting` before reading `output.fileHandleForReading` risks a pipe deadlock if `whisper-cli` emits enough stdout before consuming all of stdin. Writing stdin concurrently (e.g., on a background queue while reading stdout) avoids this.
  3. **Timer/thread safety:** `DispatchQueue.global().asyncAfter(deadline: .now() + 90)` retains `process` strongly for 90 seconds even after a 1-second run, and calls `process.isRunning`/`terminate()` concurrently with `waitUntilExit()`.
  4. **148 MB SHA-256 on every dictation:** Mapping and hashing `ggml-base.bin` on every transcription adds avoidable latency/memory churn while still leaving a TOCTOU gap before `whisper-cli` opens the path. Consider verifying on launch/engine-switch (or caching by file inode + mtime + size).

### 3. Transient BLE disconnect destroys an active preview draft
- **Where:** `Sources/Radio.swift` (lines 44–55, 115–129), `Sources/Controller.swift` (line 44)
- **Issue:** `Radio.failed(_:)` calls `reset()`, which unconditionally invokes `lost()` → `Controller.discard()`. If the remote sleeps or briefly drops BLE while the user is reviewing a finished transcript (`stage == .preview`), the draft is immediately wiped and the panel disappears—even though the user could confirm it via the UI button or after quick reconnect. Likewise, any BLE reconnect retry clears transient HUD messages (`"Controller paused"`, `"No speech detected"`).
- **Recommendation:** Only call `discard()` on `lost` when `stage == .listening`, or separate connection-loss handling from active preview dismissal.

### 4. `build.sh` nests `Notices/Notices` on repeated builds
- **Where:** `build.sh` (line 9)
- **Issue:** `cp -R Notices "$app/Contents/Resources/"` copies `Notices` *into* `PalmTalk.app/Contents/Resources/Notices/Notices` whenever `PalmTalk.app` already exists from a prior build.
- **Fix:** `rm -rf "$app/Contents/Resources/Notices" && cp -R Notices "$app/Contents/Resources/"`.

### 5. Settings popover polls permissions every 2 seconds forever
- **Where:** `Sources/PalmTalk.swift` (lines 103, 165–169)
- **Issue:** `NSPopover` keeps its `NSHostingController` alive when closed, so `Timer.publish(every: 2, ...).autoconnect()` wakes the app every 2 seconds 24/7 even when the menu bar popover is hidden.
- **Recommendation:** Drive permission refreshes from `NSPopoverDelegate` (`popoverWillShow` / `popoverDidClose`) instead of an always-on SwiftUI timer.

---

## Medium-Priority Issues (macOS APIs & UX)

### 6. `Home` button activation on macOS 14+ and terminated `lastApp`
- **Where:** `Sources/Controller.swift` (lines 222–227)
- **Issues:**
  - In macOS 14+, cooperative `NSRunningApplication.activate()` (without options) frequently fails silently when invoked from an `.accessory` app that is not itself active. Opening the target via `NSWorkspace.shared.openApplication` (or verifying activation behavior on macOS 14/15) is more reliable for bringing Codex/terminals to the front.
  - If `lastApp` has exited (`lastApp.isTerminated`), `lastApp.activate()` silently does nothing instead of notifying the user. Same when Codex is not running.

### 7. `Delivery.swift` reliability & UX rough edges
- **Where:** `Sources/Delivery.swift` (lines 54–130), `Sources/Controller.swift` (lines 181–185)
- **Issues:**
  - **Terminal `CGEvent` injection:** Posting all characters in a tight loop with `virtualKey: 0` (`kVK_ANSI_A`) and no pacing can drop/reorder characters in non-AppKit terminals (`kitty`, `Alacritty`, `Ghostty`) on long transcripts. If `app.isActive` turns false mid-loop, partial text is left behind and `Controller` displays `"Couldn’t insert. Check the field and clear any existing Codex draft."` even when in the Claude Code or Other apps profile.
  - **Codex `AXManualAccessibility` cold start:** Enabling `AXManualAccessibility` on an Electron app triggers async AX tree construction; the very first `capture(.codex)` after Codex launches may miss the focused `AXTextArea` and fall back to preview-only.
  - **Menu bar DFS on MainActor:** `Destination.navigate` performs up to 800 synchronous AX IPC calls on `@MainActor` per Left/Right press in Codex, which can noticeably lag if the menu item isn't found. It also does not check `kAXRoleAttribute == kAXMenuItemRole` or `kAXEnabledAttribute`.

### 8. Scroll cursor dependency & volume key-repeat regression
- **Where:** `Sources/Controller.swift` (lines 251–268), `Sources/KeyRemapper.swift` (lines 24–26)
- **Issues:**
  - `CGEvent(scrollWheelEvent2Source: ...)` scrolls whatever UI element sits under the current mouse pointer, not necessarily the focused pane of the active app—if the cursor is on a sidebar or another display, Up/Down will not scroll the expected view.
  - Remapping `volUp`/`volDown` to `F21` and filtering repeats via `pressed.insert(key).inserted` disables hold-to-repeat volume adjustment (and disables volume keys altogether during listening/preview). Consider excluding `0x80`/`0x81` from `KeyRemapper` unless pausing needs to suppress system volume.

### 9. BLE state machine edge cases in `Radio.swift`
- **Where:** `Sources/Radio.swift` (lines 62–81, 146–163, 207–230)
- **Issues:**
  - `didDiscoverCharacteristicsFor` ignores `error != nil`, compares raw `uuid.uuidString` instead of `CBUUID`, and checks `ready.count == 2` rather than verifying both `rxUUID` and `controlUUID` are notifying.
  - No short timeout between sending `micOpenCommand()` and receiving `audioStart`/audio frames—if the remote ignores or drops `micOpen`, PalmTalk stays stuck on `"Listening…"` for 60 seconds.
  - `.micOpenError` calls `failed(...)`, which tears down the entire BLE connection and waits 4 seconds to reconnect, rather than cancelling the single attempt.
  - Filtering by `isXiaomi($0.name)` breaks if a user renames their remote in macOS Bluetooth Settings.

### 10. Floating HUD sizing & initial popover anchoring
- **Where:** `Sources/PalmTalk.swift` (lines 178–185)
- **Issues:**
  - Hardcoded heights (`252` / `85`) can clip long messages or larger Accessibility text sizes; measuring `panel.contentView?.fittingSize` adapts automatically. Also fall back to `NSScreen.screens.first` if `NSScreen.main` is `nil`.
  - Calling `toggle()` synchronously inside `applicationDidFinishLaunching` can occasionally anchor `NSPopover` at the wrong screen corner before the status bar button has its final frame; dispatching `toggle()` asynchronously on the next main run-loop turn avoids that macOS quirk.

### 11. Zero runtime diagnostics
- **Where:** `Sources/Controller.swift` (lines 32, 195), `Sources/Recognition.swift` (line 139)
- **Issue:** `KeyRemapper(report: { _ in })`, `hidLog(_:) {}`, and `SFSpeechRecognizer` errors are all silently dropped. Adding `os.Logger` (without logging transcripts or PII) would make real-hardware troubleshooting via `log stream` significantly easier.

---

## Low-Priority / Polish & Testing

- **Lifecycle safety in `HIDEngine`:** Add `deinit { stop() }` in `Sources/HIDEngine.swift` so `Unmanaged.passUnretained(self)` registered with `IOHIDManager` can never dangle if an instance is ever deallocated before `stop()`.
- **Static `Whisper.executable` cache:** In `Sources/Recognition.swift` (lines 19–21), `executable` is a static `let` evaluated once at launch while `installed` checks `model` dynamically. Making `executable` computed lets PalmTalk detect a freshly installed `whisper-cli` without requiring a relaunch.
- **Double spaces in `cleanTranscript`:** In `Sources/Delivery.swift` (lines 26–29), `\r\n` or `\n\n` becomes `"  "`. Splitting on `CharacterSet.controlCharacters.union(.newlines)` and filtering empty segments (or collapsing whitespace) produces cleaner single-spaced output.
- **Dead code & mixed languages:** Unused `discardEventsBefore` (`Sources/HIDEngine.swift`, line 31), `RemoteKey.isDirection` (`Sources/RemoteKey.swift`, line 12), `KeyRemapper.deviceMapping()` (`Sources/KeyRemapper.swift`, line 100), duplicate `IOOptionBits(IOOptionBits(...))` (`Sources/HIDEngine.swift`, line 41), and mixed Chinese/English comments and error strings across upstream-adapted vs. new files.
- **Test coverage gaps in `Tests/Checks.swift`:**
  - `KeyRemapper.parseMappings(_:)` (~60 lines of regex + OpenStep plist parsing) has no test coverage (especially `(null)`, multi-device output, hex/decimal values, trailing garbage).
  - `ATVVProtocol` v0.4 decoding and the Xiaomi firmware 2671 swapped-capabilities workaround are untested.
  - `Controller` state-machine transitions aren't unit-tested (injecting thin protocols for `Radio`/`Recognition`/`Destination` would make the whole dictation lifecycle testable without hardware).
  - Adopting a minimal `Package.swift` (even while keeping `build.sh` for `.app` bundling) would unlock `swift test`, Xcode/SourceKit-LSP support, and clear per-assertion failure reporting.
