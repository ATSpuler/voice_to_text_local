# Voice to Text.app — macOS 13.7.8 build and deployment specification

This is the reproducible specification for installing the same native app on
a Mac running macOS 13.7.8 (Ventura). The application source and build process
are in this repository; the app was not created only as an untracked local
artifact.

## Target machine

- Operating system: macOS 13.7.8.
- CPU: either Intel `x86_64` or Apple silicon `arm64`. Check with `uname -m`.
- Build tools: Apple's Xcode Command Line Tools installed for that Mac. The
  build uses `xcrun`, `swiftc`, `plutil`, `codesign`, `file`, and `otool`.
- Network tools at runtime: Apple's `/usr/bin/ssh` and an existing key-based
  SSH path to the transcription server.
- Install location: `~/Applications/Voice to Text.app`.
- No Python, Homebrew, pip, FFmpeg, Hammerspoon, or Xcode project is required
  by the native Mac client.

The build script selects the host CPU automatically. The architecture and
deployment targets are:

| Build host | App architecture | Minimum macOS | Runs on macOS 13.7.8 |
| --- | --- | --- | --- |
| Intel Mac | `x86_64` | 10.15 | Yes, natively |
| Apple-silicon Mac | `arm64` | 11.0 | Yes, natively |

An architecture can be selected explicitly with `--arch x86_64` or
`--arch arm64`. The ordinary migration build should omit this option and use
the target laptop's native architecture.

The known original build environment was macOS 10.15.8 build `19H2036`, Intel
`x86_64`, Apple Swift 5.3.2, and macOS SDK 11.1. Its installed executable is an
ad-hoc-signed `x86_64` Mach-O with minimum macOS 10.15. Those exact old tool
versions are evidence for the existing build, not requirements for Ventura;
use the Command Line Tools supported by the Ventura laptop.

## Application specification

- Swift/AppKit menu-bar app; bundle identifier `com.local.voicetotext`.
- System frameworks: AppKit, ApplicationServices, AVFoundation, Carbon, and
  Foundation/URLSession.
- Global toggle: Cmd+Shift+L starts and stops recording without intentionally
  taking focus from the destination application.
- Audio: temporary WAV, 16 kHz, mono, 16-bit little-endian linear PCM.
- API: multipart `POST /transcribe`, field name `audio`, MIME type `audio/wav`.
- Response contract: JSON with required string `text` and optional string
  `language`.
- Timeouts: 120 seconds per upload request and 180 seconds for the resource.
- Result: copied to the pasteboard, then Cmd+V is synthesized into the app
  that was focused when recording began. If Accessibility access is missing,
  the text remains on the clipboard for a manual paste.
- Temporary audio is deleted after both success and failure.
- The app is an agent app (`LSUIElement`) and appears as `VTT` in the menu bar.
- Signing: local ad-hoc signature. No Apple Developer account, certificate,
  notarization, or App Store profile is required for these personally built
  installations.

The implementation is in `Sources/`, bundle metadata is in `Info.plist`, and
`build_and_install.sh` assembles, verifies, signs, and installs the `.app`.

## Server and connection specification

The transcription server is separate from the Mac app:

- Debian server project: `/home/mmurua/scratch/voice_to_text_local`.
- API port on the Debian server: `8000`.
- Managed local forward on the Mac: `127.0.0.1:18000`.
- SSH jump target: `al@100.107.71.56`.
- SSH destination target: `mmurua@172.16.34.29`.
- Remote process: `.venv/bin/python server.py` in tmux session
  `voice_server_native`.
- Server API uses Whisper `turbo`, auto-detects language, and uses the
  `transcribe` task rather than translation.

These connection values are runtime configuration, not compiled into the app.
They can be recreated on the Ventura laptop with:

```bash
./macos/configure_ssh_tunnel.sh \
  al@100.107.71.56 mmurua@172.16.34.29 \
  /home/mmurua/scratch/voice_to_text_local 18000 8000
```

The new laptop must have a working SSH private key and host configuration that
allow both of these non-interactive checks to succeed. Never commit the private
key to this repository.

```bash
ssh -o BatchMode=yes -o ConnectTimeout=8 al@100.107.71.56 true
ssh -o BatchMode=yes -o ConnectTimeout=8 \
  -J al@100.107.71.56 mmurua@172.16.34.29 true
```

## Build and install on the Ventura laptop

From the cloned repository:

```bash
xcode-select -p
xcrun swiftc --version
sw_vers
uname -m

./macos/build_and_install.sh --build-only
./macos/build_and_install.sh
./macos/configure_ssh_tunnel.sh \
  al@100.107.71.56 mmurua@172.16.34.29 \
  /home/mmurua/scratch/voice_to_text_local 18000 8000
```

If `xcode-select -p` reports that developer tools are missing, run
`xcode-select --install`, complete Apple's installer, and rerun the build.
Configure the tunnel before launching the app, or quit and relaunch it after
configuration.

Launch with Spotlight by searching for **Voice to Text**, or run:

```bash
open "$HOME/Applications/Voice to Text.app"
```

On Ventura, grant **Voice to Text** access in **System Settings → Privacy &
Security → Microphone** and **System Settings → Privacy & Security →
Accessibility**. Rebuilds with the same bundle identifier may occasionally
require removing and re-adding the app in those privacy lists.

## Acceptance check

1. `file ~/Applications/Voice\ to\ Text.app/Contents/MacOS/Voice\ to\ Text`
   reports the same architecture as `uname -m`.
2. `codesign --verify --deep --strict --verbose=2` succeeds for the app bundle.
3. The `VTT` menu item appears and Cmd+Shift+L starts/stops microphone capture.
4. A Spanish test remains Spanish and pastes once into TextEdit.
5. With Accessibility disabled, transcription remains on the clipboard and
   the menu reports `VTT COPY`.
6. The app reaches the server through `127.0.0.1:18000`, and quitting the app
   stops only its `voice_server_native` tmux session.
