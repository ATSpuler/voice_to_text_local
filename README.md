# Voice-to-Text Local

A Mac records speech and sends it over Tailscale to a Whisper server. Whisper
returns a transcription in the language spoken; this is dictation, not a
voice-to-voice assistant or translation service.

## Current deployment

- **Server:** Debian, RTX 4090, NVIDIA driver 560.35.03; current Tailscale IP
  `100.81.151.98`, API port `8000`.
- **Client:** macOS 10.15.8 (Catalina), Python 3.9 and FFmpeg with AVFoundation.
- **Model:** Whisper `turbo` by default. Language is auto-detected.

The old server address `100.107.71.56` is not reachable from the current
server. The clients now default to the current Tailscale IP; override it with
`VOICE_SERVER_URL` if the server address changes.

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

The native client in [`macos/`](macos/) targets macOS 10.15 and Intel x86_64.
It uses AppKit, AVFoundation, URLSession, and Carbon directly; it does not need
Python, FFmpeg, PyAudio, APSW, pip, or Hammerspoon at runtime.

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

The server defaults to `http://100.81.151.98:8000`. Change it from the `VTT`
menu with **Server Settings…**; the value is stored in `UserDefaults`, so it is
available when Spotlight launches the app. **Accessibility Setup…** opens the
corresponding Catalina privacy pane. Build without installing, when useful for
verification, with:

```bash
./macos/build_and_install.sh --build-only
```

If the server is reachable only through an SSH jump host, configure the app's
managed tunnel without committing those site-specific values to the repository:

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

## Set up the Mac Python client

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

Configure the current server address if needed:

```bash
export VOICE_SERVER_URL='http://100.81.151.98:8000'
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
and restrict access to trusted LAN/Tailscale peers with the host firewall.
