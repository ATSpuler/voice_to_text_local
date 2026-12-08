# Voice-to-Text Local

A Mac records speech and sends it to a private Whisper server. Whisper returns
a transcription in the language spoken; this is dictation, not a
voice-to-voice assistant or translation service.

## Current deployment

- **Server:** Debian, RTX 4090, NVIDIA driver 560.35.03, API port `8000`.
- **Client:** native Swift/AppKit menu-bar app on macOS 10.15.8 Catalina,
  Intel x86_64.
- **Network path:** Mac → Tailscale jump host → FortiVPN → Debian server. The
  Debian server is not directly reachable from the Mac's Tailscale network.
- **Model:** Whisper `turbo` by default. Language is auto-detected.

The native app manages an SSH ProxyJump and exposes the server locally at
`http://127.0.0.1:18000`. Site-specific SSH hosts and usernames are stored in
the Mac's `UserDefaults`, not in this repository. Port `8000` remains private;
it is not exposed directly to the Mac or the public internet.

## Set up and start the server

The setup script uses the existing NVIDIA driver; it does not install or
upgrade drivers. This server's driver supports CUDA 12.6, so the project pins
PyTorch 2.7.1 with its CUDA 12.6 runtime rather than selecting a newer,
incompatible CUDA build.

```bash
cd /home/mmurua/scratch/voice_to_text_local
bash setup_server_fixed.sh
.venv/bin/python server.py
```

The first server start downloads the Whisper model. Wait for “Model loaded
successfully” before connecting. Verify from the server with:

```bash
curl http://127.0.0.1:8000/
```

Expected health fields include `"model_loaded": true`, `"device": "cuda:0"`,
and `"gpu_available": true`. To select a different model or device, set
`VOICE_MODEL` (`turbo`, `large-v3`, etc.) or `VOICE_DEVICE` (`auto`, `cuda`, or
`cpu`) before starting. `auto` falls back to CPU if CUDA is unavailable;
`cuda` fails loudly instead.

## Native Mac app

The native client in [`macos/`](macos/) supports Intel `x86_64` from macOS
10.15 and Apple-silicon `arm64` from macOS 11. The build script selects the
build Mac's native architecture automatically. See the complete, reproducible
[macOS 13.7.8 build and deployment specification](macos/BUILD_SPECS.md) for
machine requirements, the current SSH topology, migration steps, and the
acceptance checklist.
It uses AppKit, AVFoundation, URLSession, and Carbon directly; it does not need
AppleScript, Python, FFmpeg, PyAudio, APSW, pip, Hammerspoon, or Terminal at
runtime.

Runtime responsibilities are deliberately separated:

- **Native Mac runtime:** Apple system frameworks and `/usr/bin/ssh`. The SSH
  process supplies the current private-network tunnel.
- **Build only:** the Xcode Command Line Tools compile and ad-hoc sign the app;
  they are not involved in everyday dictation.
- **Debian server:** Python, the Whisper model, CUDA/PyTorch, `curl`, and `tmux`.
  These run remotely and are not Mac client dependencies.

Build, ad-hoc sign, and install it with the Apple Command Line Tools already on
the Catalina Mac:

```bash
cd /Users/al/voice_to_text_local
./macos/build_and_install.sh
```

The script installs `~/Applications/Voice to Text.app` and registers it with
Launch Services. If the former AppleScript `VoiceToText.app` is present, the
installer preserves it as `~/Applications/VoiceToText.app.disabled` so Catalina
cannot confuse the two clients in Spotlight. Launch the native app with
**Cmd+Space**, search for **Voice to Text** (with spaces), and press Enter. It
runs as a `VTT` menu-bar item; Spotlight keeps its normal Cmd+Space shortcut.

Use **Cmd+Shift+L** to start recording, speak, then use **Cmd+Shift+L** again to
stop and transcribe. Leave the destination text field focused. The app records
a temporary 16 kHz mono PCM WAV, sends multipart field `audio` to
`/transcribe`, copies the returned text to the clipboard, and pastes it into
the app that was focused when recording began. Audio is removed after success
or failure. Whisper auto-detects the language and the app does not request
translation.

On first use, allow microphone access. For automatic paste, also enable
**Voice to Text** under **System Preferences → Security & Privacy → Privacy →
Accessibility**. Without Accessibility permission, the result remains on the
clipboard and the app reports **Copied — press Cmd+V**.

For a direct-server installation, the app's source default is
`http://100.81.151.98:8000`. The current deployment enables the managed tunnel,
which overrides that URL with `http://127.0.0.1:18000`. Settings are stored in
`UserDefaults`, so Spotlight launches do not depend on shell environment
variables. **Server Settings…** edits the direct URL, and **Accessibility
Setup…** opens the corresponding Catalina privacy pane. Build without
installing, when useful for verification, with:

```bash
./macos/build_and_install.sh --build-only
```

The current server is reachable only through an SSH jump host. Configure the
app's managed tunnel without committing those site-specific values to the
repository:

```bash
./macos/configure_ssh_tunnel.sh \
  JUMP_USER@JUMP_HOST DESTINATION_USER@DESTINATION_HOST \
  /absolute/path/to/voice_to_text_local 18000 8000
```

Relaunch the app afterward. It will use the system `/usr/bin/ssh` in batch mode,
start `server.py` in a `voice_server_native` tmux session when needed, create a
localhost forward, and wait for the Whisper health endpoint before accepting a
recording. It monitors the connection and reconnects automatically if the SSH
forward disappears. This requires existing key-based SSH access; the app never
stores an SSH password. Run `./macos/configure_ssh_tunnel.sh --disable` to
return to the direct server URL.

If recording, upload, or paste fails, open the `VTT` menu for the current
status and last successful result. The app does not display macOS notification
banners; `VTT COPY` means the result is on the clipboard for manual Cmd+V, and
`VTT !` means the menu contains an error. Network requests allow up to 120 seconds.
The existing Python clients and `transcriptions.db` remain unchanged.

## Legacy Mac Python clients (optional)

The existing Python clients and database are retained for compatibility and
development, but `Voice to Text.app` does not invoke or depend on them. They
require their own Python/FFmpeg setup and a reachable HTTP endpoint.

Use the existing Python 3.9 environment, and install only the HTTP dependency:

```bash
python -m pip install 'requests>=2.31.0'
```

The database uses Python's built-in `sqlite3`; neither APSW nor PyAudio is
needed. Install/use an FFmpeg build with AVFoundation support and check the
microphone device if necessary:

```bash
ffmpeg -f avfoundation -list_devices true -i ""
```

macOS may require microphone permission for Terminal (or the app launching the
client) under **System Preferences → Security & Privacy → Microphone**.

With the native app's managed tunnel running, legacy clients can use its local
forward. Otherwise, establish an equivalent SSH forward first:

```bash
export VOICE_SERVER_URL='http://127.0.0.1:18000'
```

Then run one of:

```bash
python client_simple.py          # record, transcribe files, history
python client_simple_toggle.py   # press c to record, c again to transcribe;
                                 # copies the result with pbcopy
python client_streaming.py       # continuous 5-second chunks; Ctrl-C to stop
```

Streaming sends every chunk, including silence; Whisper can hallucinate text on
quiet audio (a one-second silent test returned “Thank you.”). Five-second
chunks are recommended; longer chunks may lose their final words. Use manual
recording when silence artifacts matter.

The clients store transcriptions in `transcriptions.db`; audio files are
removed after transcription. Spanish and other languages are returned as
spoken: the API explicitly requests Whisper's `transcribe` task, not `translate`.

## API

- `GET /` — health and model/device status
- `GET /model-info` — loaded model details
- `POST /transcribe` — multipart field `audio`, returns `text`, detected
  `language`, and Whisper segments

The service has no API authentication. Keep port 8000 off the public internet
and access it only through the private network and SSH tunnel.
