# Native macOS client — implementation handoff

**Status:** Plan only. No native app has been built or tested on the Catalina Mac.
The next Pi instance should implement and test this on the Mac itself; do not
change `/home/mmurua/scratch/vtv`.

## Goal and user flow

Build a small native **Voice to Text.app** for macOS 10.15.8 (Catalina),
installable in `~/Applications` and launchable with **Cmd+Space**, searching
for “Voice to Text”, then Enter. Cmd+Space remains Spotlight's shortcut; do
not register it for recording.

Once launched, the app stays available from a menu-bar item. Register
**Cmd+Shift+L** as a global start/stop recording shortcut (also offer the same
action in the menu). The user can leave the destination text field focused,
toggle recording, speak, and have the returned transcription pasted there.
This replaces the Terminal/Hammerspoon/socket workflow for the native client.

## Implementation constraints

- Use Swift + AppKit, AVFoundation, Foundation/URLSession and Carbon's global
  hot-key API. No Python, pip, FFmpeg, PyAudio, APSW or Hammerspoon at runtime.
- Target macOS 10.15 and Intel `x86_64`; build on the Catalina laptop with its
  installed Xcode/Command Line Tools. Do not require a newer macOS SDK/runtime.
- Record temporary mono 16 kHz, 16-bit PCM WAV with `AVAudioRecorder`.
  Declare `NSMicrophoneUsageDescription` in the app's `Info.plist` and handle
  permission denial with a visible message.
- POST multipart field `audio` to `/transcribe`, with `audio/wav`. Use the
  configured server URL (default `http://100.81.151.98:8000`) and a request
  timeout of at least 120 seconds. Store the URL in `UserDefaults` and provide
  a simple way to edit it; Spotlight-launched apps cannot rely on shell env
  variables.
- The server already calls Whisper with `task="transcribe"` and auto-detects
  language. Do not translate or force English. Display the returned language
  and text in the app's status/result UI.
- Delete the temporary WAV after success or failure.

## Paste and permission behavior

At recording start, remember the frontmost target app. On successful response,
write the text to the macOS pasteboard, reactivate that target, then send Cmd+V.
Use the appropriate Accessibility trust check and show clear setup guidance
for enabling the app under **System Preferences → Security & Privacy →
Privacy → Accessibility**. If Accessibility permission is absent, leave the
text on the pasteboard and show “Copied — press Cmd+V”; never lose the result.

The status/menu UI must not steal focus when the global shortcut starts or
stops recording. Verify this on Catalina. If the status-item interaction or
`LSUIElement` setup interferes with Spotlight indexing/focus, prefer a normal
AppKit app bundle with a small window; the hotkey and focus-preserving paste
remain the primary interaction.

## Build/install deliverables

Keep the Swift source, `Info.plist`, and a reproducible build/install script in
this repository (suggested directory: `macos/`). The script should use the
locally installed Apple toolchain to build a `.app` bundle, ad-hoc sign it for
local use, and install/copy it to `~/Applications/Voice to Text.app`. Do not
commit build products, certificates, keys, or user-specific server settings.
Add Catalina-specific build/run instructions to the README. Do not remove the
existing Python clients until native-app acceptance passes.

## Acceptance checklist on the Mac

1. Confirm `sw_vers` reports 10.15.8 and record the available Xcode/Swift
   versions; build with the repository script without downloading a newer OS.
2. Launch by Cmd+Space → “Voice to Text”; confirm Spotlight finds it after
   installation and the app shows a menu-bar/status item.
3. Confirm the first microphone-use prompt appears and permission denial is
   reported clearly. With permission granted, Cmd+Shift+L starts/stops recording
   without changing the destination app's focus.
4. From TextEdit, dictate a Spanish sentence. Confirm the output stays Spanish,
   the TextEdit cursor remains the destination, and the text is pasted once.
5. Revoke Accessibility permission and repeat: transcription must still appear
   on the pasteboard with an explicit manual-paste prompt.
6. Test server unavailable, HTTP error, empty/short recording, and normal English
   dictation; show actionable status and clean up temporary audio in each case.
7. Verify the app uses the current Tailscale URL and works when the Mac can
   reach `http://100.81.151.98:8000/`.

Keep this MVP to push-to-talk dictation and pasteback. Continuous streaming,
launch-at-login, wake words, and transcription-history UI are separate follow-up
work; preserve the existing Python clients and database for now.
