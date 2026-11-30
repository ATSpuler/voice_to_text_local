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

The native Catalina app is not built yet. The implementation/build handoff for
an app launched from Spotlight is in [`MACOS_NATIVE_APP_PLAN.md`](MACOS_NATIVE_APP_PLAN.md).
The existing Python clients remain available until that app is built and
accepted on the Mac.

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
