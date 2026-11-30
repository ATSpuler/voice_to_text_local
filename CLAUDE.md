# Voice-to-Text Local

## Current setup

- **Server:** Debian `debian`, RTX 4090 (24 GB), NVIDIA driver 560.35.03,
  Tailscale `100.81.151.98`, API port 8000.
- **Client target:** macOS 10.15.8 (Catalina), Python 3.9, FFmpeg with
  AVFoundation.
- **Model:** OpenAI Whisper `turbo`, CUDA when available, language autodetected.
- **Current server environment:** project `.venv`, PyTorch 2.7.1+cu126.
  The previous globally installed PyTorch CUDA 13 build was incompatible with
  driver 560; do not upgrade the NVIDIA driver to work around that mismatch.

## Setup and run

The native Catalina client is not implemented yet. Read
`MACOS_NATIVE_APP_PLAN.md` before building it on the Mac.

Server environment and GPU check:

```bash
bash setup_server_fixed.sh
.venv/bin/python server.py
```

The Whisper model is cached on first server startup. Health check:

```bash
curl http://127.0.0.1:8000/
```

Mac client dependency: `requests`; local SQLite uses Python's built-in
`sqlite3`. FFmpeg must include AVFoundation, and macOS microphone permission
must be granted to the terminal/app recording audio.

Set `VOICE_SERVER_URL` on the Mac if the server's Tailscale IP changes. Current
default: `http://100.81.151.98:8000`. Server SSH orchestration also accepts
`VOICE_SERVER_HOST`, `VOICE_SERVER_USER`, and `VOICE_SERVER_PATH`.

## Behavior

- `client_simple.py`: interactive recording, files, transcription history.
- `client_simple_toggle.py`: toggle recording; copies transcription with
  `pbcopy`; Unix socket supports external hotkey integrations.
- `client_streaming.py`: continuous audio chunks (5 seconds by default); it
  submits silence too, and Whisper may hallucinate short text on quiet audio.
  Five-second chunks are recommended; longer chunks may lose final words.
- Audio is temporary and deleted after processing; transcriptions are stored
  in `transcriptions.db`.
- The API explicitly calls Whisper with `task="transcribe"`, not `translate`,
  so Spanish remains Spanish.

## Recovery validation

Server setup completed and CUDA access verified on the RTX 4090. Whisper Turbo
loaded successfully on CUDA and the health/model-info endpoints returned OK.
The test server process was stopped afterward; the Mac microphone/client has
not been tested on the Catalina machine in this session.
