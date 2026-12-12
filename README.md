# Voice-to-Text Local

A Mac records speech and sends it to a private Whisper server. Whisper returns
a transcription in the language spoken; this is dictation, not a
voice-to-voice assistant or translation service. The same server is also the
shared STT backend for VtV (`/home/mmurua/scratch/vtv`), so the 24 GB box holds
one Whisper model instead of two.

## Current deployment

- **Server:** Debian, RTX 4090, NVIDIA driver 560.35.03, API port `8000`.
- **Client:** native Swift/AppKit menu-bar app on macOS 10.15.8 Catalina,
  Intel x86_64.
- **Network path:** Mac → Tailscale jump host → FortiVPN → Debian server. The
  Debian server is not directly reachable from the Mac's Tailscale network.
- **Engine/model:** faster-whisper (CTranslate2) with Whisper `large-v3` by
  default, `int8_float16` on CUDA; language is auto-detected. The model cache is
  `~/models/vtv/whisper`, shared with VtV's local fallback.
- **VRAM:** about 1.9 GB with `large-v3`, about 1.3 GB with `turbo`.
- **Clients:** the Mac clients and VtV call the HTTP API; neither loads the
  model in its own process.

The native app manages an SSH ProxyJump and exposes the server locally at
`http://127.0.0.1:18000`. Site-specific SSH hosts and usernames are stored in
the Mac's `UserDefaults`, not in this repository. Port `8000` remains private;
it is not exposed directly to the Mac or the public internet.

## Set up and start the server

The setup script uses the existing NVIDIA driver; it does not install or
upgrade drivers. The PyTorch 2.7.1+cu126 pin remains for the old
openai-whisper rollback; the active server uses faster-whisper, which does not
need PyTorch.

```bash
cd /home/mmurua/scratch/voice_to_text_local
bash setup_server_fixed.sh
.venv/bin/python server.py
```

The first transcription downloads the Whisper model into `VOICE_MODEL_DIR`;
service start and status probes do not. Verify from the server with:

```bash
curl http://127.0.0.1:8000/
```

Expected health fields include `"engine": "faster-whisper"`,
`"device": "cuda"`, `"compute_type": "int8_float16"`, and
`"gpu_available": true`. `"model_loaded"` is `false` until the first
`/transcribe` (the model is loaded lazily) and after an idle drop.

| Variable | Default | Meaning |
|---|---|---|
| `VOICE_MODEL` | `large-v3` | faster-whisper model: `large-v3`, `turbo`, or a Hugging Face repo id |
| `VOICE_MODEL_DIR` | `~/models/vtv/whisper` | model cache; shared with VtV |
| `VOICE_DEVICE` | `auto` | `auto`, `cuda`, or `cpu`; `auto` falls back to CPU, `cuda` fails loudly |
| `VOICE_COMPUTE` | `int8_float16` on CUDA, `int8` on CPU | CTranslate2 compute type |
| `VOICE_HOST` / `VOICE_PORT` | `0.0.0.0` / `8000` | API bind address (ignored when systemd passes the socket) |
| `VOICE_MODEL_IDLE_SECONDS` | `0` | drop the model after this many seconds without a transcription; the installed unit sets `900` |
| `VOICE_IDLE_EXIT_SECONDS` | `0` | stop the process after this many seconds without a transcription; the installed unit sets `900` and hands the port to `voice-stt.socket` |

`large-v3` is the default because it preserves VtV's short-utterance gate. On
the real ambient recordings, `large-v3` reported `no_speech_prob` 0.88–0.90 and
the gate rejected the 1 s noise clips; `turbo` reported 0.00 and accepted every
one. `turbo` is about 0.6 GB smaller and faster, but use it only for Mac-only
dictation, not the shared VtV service.

## Shared STT service (VtV + Mac)

Run one `server.py` on the Debian box. VtV points at it instead of loading its
own copy:

```bash
# VtV environment (or a vtv.service drop-in)
VTV_STT_URL=http://127.0.0.1:8000
```

With `VTV_STT_URL` set, `vtv.stt.make_stt()` returns `RemoteSTT`; VtV sends raw
16 kHz float32 PCM to `POST /transcribe/pcm` and receives the same
`no_speech_prob`/`avg_logprob` metadata its gates use. If the URL is set but the
service is down, VtV fails closed rather than silently loading a second model.
Start the STT service before VtV.

Benefits on this box:

- one model in VRAM instead of two, and one CUDA context instead of two;
- one serialized inference queue, so Mac dictation and VtV turns cannot
  time-slice two models;
- the model loads on the first transcription and is dropped and stopped after
  15 quiet minutes; the systemd socket starts the service again on the next
  connection (see below).

Measured on the RTX 4090 with a 4.1 s clip: the previous openai-whisper server
used ~5.3 GB of VRAM and 1.4 s; faster-whisper `large-v3` uses ~1.9 GB and
0.28 s warm (`turbo` ~1.3 GB and 0.12 s, with the gate caveat above).

The service is supervised by a user socket and service (not enabled at boot;
this is a shared GPU box). Start the **socket**, so the service can exit on
idle and the next connection starts it again:

```bash
systemctl --user link "$PWD/voice-stt.socket" "$PWD/voice-stt.service"
systemctl --user start voice-stt.socket
systemctl --user status voice-stt.socket voice-stt.service
```

`start_voice_system.sh` checks the health endpoint first, then starts
`voice-stt.socket` (never a tmux copy, which would be invisible to systemd
and hold the model forever). `stop_voice_system.sh` stops the socket first so
it cannot wake the service again, then the service and any legacy tmux
session. A direct `systemctl --user start voice-stt.service` is also safe when
the socket is not already listening: its idle exit hands port 8000 to
`voice-stt.socket`.

### Idle unload and shutdown

Only a real `/transcribe` request counts as work. The Mac clients' `GET /`
status polls and VtV's 60 s `/health` probe do not keep anything warm; counting
them was why the model used to stay resident for as long as any client was
open.

Two timers run from the last transcription; the installed unit sets both to
15 minutes, so the model and the process go together:

- **900 s** (`VOICE_MODEL_IDLE_SECONDS`): drop the model. This returns ~1.5 GiB
  of the ~1.9 GiB; the CUDA context (~0.4 GiB) stays with the process. Dropping
  the model also asks glibc to return the freed host heap (`malloc_trim`):
  without it RSS settled at 5.0 GB after two reload cycles, with it at 0.6 GB.
  Set this lower (for example `300`) to free VRAM earlier while keeping the
  process warm.
- **900 s** (`VOICE_IDLE_EXIT_SECONDS`): stop the process, returning the CUDA
  context and the host RSS. The port is handed to `voice-stt.socket` when the
  service was started directly; a socket-triggered service leaves the socket
  listening anyway. The next connection starts the service and the model loads
  lazily on the first `/transcribe` (~4 s), not on `/` or `/health`.

The model therefore loads on the first transcription, not at service start.
`GET /` keeps answering with `model_loaded: false` after the drop and while
the process is stopped (the socket wakes it). VtV's first turn after more than
15 quiet minutes pays the reload; its own warm-up does a real transcription at
startup, so ordinary sessions stay warm.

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
start `voice-stt.socket` when needed (the first connection starts the
service), create a localhost forward, and wait for the Whisper health endpoint
before accepting a recording. It monitors the connection and reconnects
automatically if the SSH forward disappears. This requires existing key-based SSH access; the app never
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

- `GET /` — health, engine, model/device status
- `GET /model-info` — loaded model details
- `POST /transcribe` — multipart field `audio`; returns `text`, detected
  `language`, `language_probability`, `no_speech_prob`, `avg_logprob`, and
  `segments`
- `POST /transcribe/pcm` — raw mono PCM body with query parameters
  `format=f32|f16|i16` (default `f32`), `sample_rate=16000`, optional
  `language`, optional `beam_size`; the low-latency path used by VtV

The `/transcribe` response keeps the old `text`, `language`, and `segments`
fields, so the existing Mac clients need no change.

The service has no API authentication. Keep port 8000 off the public internet
and access it only through the private network and SSH tunnel.
