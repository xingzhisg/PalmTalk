# PalmTalk 0.4.6

A macOS 14+ menu bar controller for the Xiaomi Bluetooth Remote Control 2 Pro. The included local build targets Apple silicon and is ad-hoc signed. Keep a copy outside the temporary workspace before rebooting. Rebuilding or moving it may require granting permissions again.

## First run

1. Quit other remote controllers. Pair the remote in System Settings → Bluetooth by holding Home and Menu together.
2. Open PalmTalk.app. The settings window opens on launch. Closing it keeps PalmTalk running. Click the Dock icon, the menu bar waveform, or reopen the app in Finder to show settings again. Select the language and speech engine. On macOS 26+, choose Install Apple language model if offered. This downloads speech assets for the selected language. PalmTalk uses the installed SpeechTranscriber when available, with on-device Dictation as a fallback. Audio stays local.
3. The device name confirms macOS sees the remote. Click Connect remote and allow Bluetooth. Allow Input Monitoring for hardware buttons and Accessibility for mapping and text delivery. Apple recognition also needs Speech Recognition. Reopen PalmTalk if macOS asks. Look for Voice Connected and Buttons Ready. If a rebuild loses Input Monitoring, re-enable PalmTalk under System Settings → Privacy & Security → Input Monitoring and quit and reopen the app. Until then arrow buttons can reach Terminal directly. PalmTalk remembers the Bluetooth ID after successful negotiation. To switch, use Remote in settings while connected or choose Automatic to forget the saved selection. Keep one Xiaomi controller connected for button mapping.
4. Test with **Other apps** in a blank TextEdit document. Close the settings window and click inside the document. Hold the remote voice key and release to see the preview. Press Back to discard or OK to insert.
5. For **Codex**, focus an empty multiline prompt in the desktop app before recording. OK attempts to insert, then sends Return only after verifying the field, window, title and exact text. Check the resulting draft if verification fails. A missing accessible field gives preview only. For **Terminal · Codex / Claude**, focus Terminal, iTerm2, Ghostty, kitty or Alacritty. With a preview, OK types a single line. Review it, then press OK again to send Return. **When idle, OK sends Return to the active supported terminal even without a preceding dictation. This can execute an existing command.** Other apps require a writable accessibility text selection. Terminal tab and screen contents can change within the same accessibility element.

## Check the microphone

With settings open, hold the remote voice key and speak, then release. Last button shows HID input. Some remotes signal a voice request directly over Bluetooth without sending a keyboard event. Audio shows duration and peak signal level after capture. Test microphone requests five seconds of remote audio directly and previews the result without sending it to any app. If the remote requires a physical press, hold its voice key during this test. End test clears the preview.

## Buttons

- Voice starts dictation. A second voice request or 60 seconds ends a recording. Back discards during capture, recognition, or preview. An unexpected disconnect stops capture or pending delivery. Transcription can finish offline and a preview survives reconnection. Click Send or Insert to confirm while the remote is unavailable. The original field must still be focused. Previews expire after 90 seconds. Disconnect, pause or quit to discard immediately.
- OK confirms a visible draft. While idle, Back sends Escape. In Terminal.app, Up and Down invoke Line Up and Line Down. Hold to repeat. Terminal needs scrollback in the active tab. Other apps use wheel scrolling. Close the test or transcript preview first with Back. Left and Right select Terminal tabs or Codex desktop tasks through the app menu. In Terminal, they switch tabs even when a CLI is running. A missing tab command shows a message. Other editors use Command-Shift-arrow.
- Home activates running Codex or the most recently captured app in the selected profile when available. Menu or TV cycles profiles. Power pauses or resumes. Volume adjusts system sound and repeats briefly while held, including during preview.
- Disconnect or quit to restore the device-specific mapping. If a forced quit leaves inert keys, disconnect and reconnect the Bluetooth device.

## Local Whisper

Run `./setup-whisper.sh` from this directory with Homebrew and network access, then reopen PalmTalk. It installs Homebrew whisper-cpp if missing and verifies the multilingual base model against the checksum from MI-AO. It can reuse a matching model from ~/.cache/mi-ao. Quit PalmTalk before setup. The script rebuilds PalmTalk.app alongside the source using the local whisper.cpp headers and library. Open that build and select Native Whisper. Keep Homebrew whisper-cpp installed. The native backend retains verified weights, creates fresh inference state per recording, and supports cancellation. The included portable build offers Apple on-device speech and an optional Whisper CLI fallback that streams in-memory WAV through pipes. CLI mode starts a process for each recording. Both modes cache model verification until the file identity, size or timestamps change. Recognition uses the selected language, with Chinese for Mandarin and Cantonese.

PalmTalk keeps speech and drafts in memory, uses no clipboard, and persists settings, the selected Bluetooth ID and the optional model. Diagnostic events in Console under local.palmtalk.controller omit speech, transcripts and device names. A visible preview may appear in screen captures or screen sharing. It does not control retention in destination apps or their agent services. The app uses the system hidutil executable to inspect device mappings. There are no configurable commands.

## Build and checks

Run `./build.sh` with a Swift 6 toolchain. Run `./test.sh` or `swift test` for XCTest coverage of protocol, audio, process cancellation, mapping and delivery policy. Open Package.swift in Xcode for development. To opt into native Whisper when building from source, set PALMTALK_WHISPER_PREFIX to the Homebrew whisper-cpp prefix before running ./build.sh or swift test. Live radio, speech assets, privacy permissions and agent integration require testing on the target Mac.

Audio protocol and decoder adapted from MI-AO d6019bc. HID reader, device mapping and key definitions adapted from MiRemote e163ab0. See Notices for the upstream licenses.
