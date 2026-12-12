# Voice-to-Text Local

## Current setup

- **Server:** Debian `debian`, RTX 4090 (24 GB), NVIDIA driver 560.35.03,
  Tailscale `100.81.151.98`, API port 8000.
- **Client target:** macOS 10.15.8 (Catalina), Python 3.9, FFmpeg with
  AVFoundation.
- **Model:** Whisper `large-v3` through faster-whisper (CTranslate2),
  `int8_float16` on CUDA, language autodetected. `VOICE_MODEL=turbo` is
  available (~1.3 GB) but it breaks VtV's F1 gate on real ambient clips;
  `large-v3` uses ~1.9 GB.
- **Current server environment:** project `.venv`, faster-whisper 1.2.1 and
  CTranslate2 4.9.2. PyTorch 2.7.1+cu126 and openai-whisper remain installed
  only for the old `server.py` rollback in git and the CUDA check in the setup
  script. The previous globally installed PyTorch CUDA 13 build was
  incompatible with driver 560; do not upgrade the NVIDIA driver to work
  around that mismatch.
- **Shared STT:** this one server is also VtV's STT backend. Set
  `VTV_STT_URL=http://127.0.0.1:8000` on VtV; it then uses `RemoteSTT` and
  does not load its own Whisper copy. Start this server before VtV. The user
  socket `voice-stt.socket` starts the service on demand and stays listening
  after the service exits; `voice-stt.service` drops the model and exits after
  15 quiet minutes, returning the whole GPU. Neither is enabled at boot.

## Setup and run

The native Catalina client is not implemented yet. Read
`MACOS_NATIVE_APP_PLAN.md` before building it on the Mac.

Server environment and GPU check (`setup_server_fixed.sh` validates both
PyTorch and CTranslate2 CUDA):

```bash
bash setup_server_fixed.sh
.venv/bin/python server.py
```

The Whisper model is cached on the first transcription in
`VOICE_MODEL_DIR` (default `~/models/vtv/whisper`). Health check:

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
- `/transcribe` keeps the Mac client contract (multipart `audio`);
  `/transcribe/pcm` accepts raw 16 kHz float32 for VtV and returns the
  `no_speech_prob`/`avg_logprob` metadata its gates use.
- One inference lock serializes requests. Mac dictation and VtV queue rather
  than running two models concurrently.

## Recovery validation

Server setup completed and CUDA access verified on the RTX 4090 for both
PyTorch and CTranslate2. faster-whisper `large-v3` loaded on CUDA (~1.9 GB),
and both `/transcribe` and `/transcribe/pcm` returned correct transcripts for
natural human recordings (English and Spanish). Real 1 s ambient clips were
rejected by VtV's gate (`no_speech_prob` 0.88–0.90), while real wake speech was
accepted. The test server process was stopped afterward; the live Mac
microphone/client has not been tested on the Catalina machine in this session.
