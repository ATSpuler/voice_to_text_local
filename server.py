#!/usr/bin/env python3
"""Shared Whisper transcription API (faster-whisper / CTranslate2).

One loaded model serves both the Mac dictation clients and VtV. VtV calls the
raw-PCM endpoint because it needs segment metadata (`no_speech_prob`,
`avg_logprob`) for its short-utterance gate; the Mac clients keep using the
multipart `/transcribe` endpoint, so no client change is required.

The previous openai-whisper implementation is in git (`git show b7c4b6f:server.py`)
for rollback.
"""

from __future__ import annotations

import asyncio
import gc
import os
import shlex
import socket
import subprocess
import tempfile
import time
from contextlib import asynccontextmanager
from threading import Lock
from typing import Optional

import numpy as np
from fastapi import FastAPI, File, HTTPException, Query, Request, UploadFile
from fastapi.middleware.cors import CORSMiddleware

DEFAULT_MODEL = "large-v3"
DEFAULT_MODEL_DIR = os.path.expanduser("~/models/vtv/whisper")
MAX_PCM_SECONDS = 600

model = None
loaded = {"model": None, "device": None, "compute_type": None}
gpu_count = 0
inference_lock = Lock()
# Only a real transcription is work. Status probes (`GET /` from the Mac
# clients, `/health` from VtV) are cheap and must not pin the GPU or the
# process. `IDLE_SECONDS` drops the model (most of the VRAM); `EXIT_SECONDS`
# stops the process (the CUDA context left behind by a model drop) and hands
# the port to `voice-stt.socket`, which starts the service again on the next
# connection. 0 disables a timer; the installed unit sets both.
IDLE_SECONDS = float(os.environ.get("VOICE_MODEL_IDLE_SECONDS", "0") or 0)
EXIT_SECONDS = float(os.environ.get("VOICE_IDLE_EXIT_SECONDS", "0") or 0)
SOCKET_UNIT = os.environ.get("VOICE_SOCKET_UNIT", "voice-stt.socket")
last_work = time.monotonic()

# Set in __main__ before uvicorn starts. The process only exits when it owns
# its listening socket, so it can close it and hand the port to the socket
# unit. A `uvicorn server:app` run leaves this None and keeps the old
# always-resident behaviour.
listener: Optional[socket.socket] = None
socket_activated = False


def _cuda_device_count() -> int:
    """Ask CTranslate2, not PyTorch: this server does not import torch."""
    try:
        import ctranslate2

        return int(ctranslate2.get_cuda_device_count())
    except Exception:  # noqa: BLE001 - a broken CUDA runtime means no GPU
        return 0


def _pick_device(requested: str) -> str:
    if requested not in {"auto", "cuda", "cpu"}:
        raise ValueError("VOICE_DEVICE must be auto, cuda, or cpu")
    if requested == "cpu":
        return "cpu"
    if gpu_count <= 0:
        if requested == "cuda":
            raise RuntimeError("VOICE_DEVICE=cuda, but CTranslate2 cannot access CUDA")
        return "cpu"
    return "cuda"


def _pick_compute(device: str, requested: Optional[str]) -> str:
    if requested:
        compute = requested
    else:
        compute = "int8_float16" if device == "cuda" else "int8"
    # CTranslate2 rejects float16 compute on CPU; keep the intent (int8) instead.
    if device == "cpu" and compute in {"int8_float16", "float16"}:
        compute = "int8"
    return compute


def load_model() -> None:
    """Load one model for every client, once per server process."""
    global model, gpu_count
    from faster_whisper import WhisperModel

    name = os.environ.get("VOICE_MODEL", DEFAULT_MODEL)
    gpu_count = _cuda_device_count()
    device = _pick_device(os.environ.get("VOICE_DEVICE", "auto").lower())
    compute = _pick_compute(device, os.environ.get("VOICE_COMPUTE"))
    download_root = os.environ.get("VOICE_MODEL_DIR", DEFAULT_MODEL_DIR)
    os.makedirs(download_root, exist_ok=True)

    print(
        f"Loading faster-whisper {name} on {device} ({compute}); "
        f"cache {download_root} ...",
        flush=True,
    )
    model = WhisperModel(
        name,
        device=device,
        compute_type=compute,
        download_root=download_root,
    )
    loaded.update(model=name, device=device, compute_type=compute)
    print(f"Model loaded successfully on {device}", flush=True)


def _trim_heap() -> None:
    """Return freed heap pages to the OS after a model drop.

    CTranslate2 allocates the host copy of the weights with malloc. Dropping
    the model frees them, but glibc keeps the arenas, so RSS stays high and the
    next load allocates a second generation (measured 1.7 -> 5.0 GB over two
    cycles). ``malloc_trim`` is glibc-specific and a no-op elsewhere.
    """
    try:
        import ctypes

        ctypes.CDLL("libc.so.6").malloc_trim(0)
    except Exception:  # noqa: BLE001 - not glibc, nothing to trim
        pass


def _drop_model_locked() -> None:
    """Drop the model while holding ``inference_lock``, returning its VRAM.

    CTranslate2 keeps its CUDA context (~0.4 GB) until the process exits, so
    this frees the bulk of the footprint, not all of it. The next request
    reloads (measured 4.0 s) instead of failing.
    """
    global model
    if model is None:
        return
    model = None
    loaded["model"] = None
    gc.collect()
    _trim_heap()
    print("Idle: model unloaded, VRAM released", flush=True)


def _release_listener() -> None:
    """Close our listening socket so the socket unit can take the port."""
    global listener
    if listener is None:
        return
    try:
        listener.close()
    except OSError:
        pass
    listener = None


def _schedule_socket_wake() -> None:
    """Start the socket unit after this process is gone.

    systemd refuses to start a socket whose service is still active, and a
    direct start would also race the kernel's release of the listener. A
    transient timer retries a moment later, when the service is inactive.
    """
    if socket_activated:
        return
    unit = f"voice-stt-wake-{os.getpid()}-{time.time_ns() % 1_000_000}"
    # The service is still "active" for a moment after the main process exits;
    # systemd refuses to bind a socket whose service is active. Retry until the
    # unit is fully stopped, then leave the socket listening for the next
    # request.
    start = f"systemctl --user start {shlex.quote(SOCKET_UNIT)}"
    script = (
        "for _ in 1 2 3 4 5 6 7 8 9 10; do "
        f"{start} && exit 0; sleep 0.5; done; exit 1"
    )
    try:
        subprocess.run(
            [
                "systemd-run", "--user", "--on-active=1", "--collect",
                f"--unit={unit}",
                "/bin/sh", "-c", script,
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=10,
            check=False,
        )
    except Exception:  # noqa: BLE001 - no systemd, no handoff
        pass


def _exit_idle() -> None:
    """Stop the process and leave a listener for the next connection.

    A socket-triggered service already has a listener. A service started
    directly schedules the socket unit and exits; the timer starts the socket
    after systemd has finished tearing this unit down.
    """
    print(
        f"Idle: no transcription for {EXIT_SECONDS / 60:.0f} min; stopping "
        f"(next connection wakes {SOCKET_UNIT})",
        flush=True,
    )
    _release_listener()
    _schedule_socket_wake()
    # The model is already dropped and the listener is closed; skip uvicorn's
    # graceful path so the exit status is 0 and systemd does not restart us.
    os._exit(0)


async def _idle_loop() -> None:
    """Drop the model, then stop the process, after work goes stale."""
    thresholds = [t for t in (IDLE_SECONDS, EXIT_SECONDS) if t > 0]
    interval = max(1.0, min(15.0, min(thresholds) / 4))
    while True:
        await asyncio.sleep(interval)
        now = time.monotonic()
        idle_for = now - last_work
        drop_due = model is not None and IDLE_SECONDS > 0 and idle_for >= IDLE_SECONDS
        exit_due = (
            EXIT_SECONDS > 0 and listener is not None and idle_for >= EXIT_SECONDS
        )
        if not drop_due and not exit_due:
            continue
        # Never pull the rug out from under an in-flight transcription.
        if not inference_lock.acquire(blocking=False):
            continue
        try:
            idle_for = time.monotonic() - last_work
            if (
                EXIT_SECONDS > 0
                and listener is not None
                and idle_for >= EXIT_SECONDS
            ):
                _drop_model_locked()
                _exit_idle()
                return
            if model is not None and IDLE_SECONDS > 0 and idle_for >= IDLE_SECONDS:
                _drop_model_locked()
        finally:
            inference_lock.release()


@asynccontextmanager
async def lifespan(_app: FastAPI):
    """Serve immediately; the model loads on the first transcription.

    Eager loading made every socket reactivation (including a harmless
    ``GET /``) pay the 4 s model load and allocate the GPU. That defeats the
    idle exit and makes status polling indistinguishable from work.
    """
    task = None
    if IDLE_SECONDS > 0 or EXIT_SECONDS > 0:
        task = asyncio.create_task(_idle_loop())
        limits = []
        if IDLE_SECONDS > 0:
            limits.append(f"model drop after {IDLE_SECONDS:.0f}s")
        if EXIT_SECONDS > 0:
            if listener is not None:
                limits.append(f"process exit after {EXIT_SECONDS:.0f}s")
            else:
                limits.append("process exit disabled (listener not owned)")
        print("Idle: " + ", ".join(limits) + " without a transcription", flush=True)
    print("Model loads on the first transcription", flush=True)
    try:
        yield
    finally:
        if task is not None:
            task.cancel()


app = FastAPI(title="Shared Whisper STT", version="0.3.0", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.middleware("http")
async def _touch(request: Request, call_next):
    """Only a real transcription keeps the model and the process warm.

    ``GET /`` is the status page the Mac clients poll every ~10 s and
    ``/health`` is VtV's 60 s keepalive. Counting either would pin the GPU for
    as long as any client stays open, which is exactly the leak the timer
    exists to prevent. VtV warms the shared model with a real transcription
    when it starts, so an idle gap costs one reload on its next turn.
    """
    global last_work
    path = request.url.path
    counted = path.startswith("/transcribe")
    if counted:
        last_work = time.monotonic()
    response = await call_next(request)
    if counted:
        last_work = time.monotonic()
    return response


@app.get("/health")
async def health():
    """Liveness probe; it does not keep the idle timer warm."""
    return {"status": "ok", "model_loaded": model is not None}


def _run(
    audio,
    language: Optional[str],
    beam_size: int,
    vad_filter: bool,
):
    """Transcribe one clip and return text, language and gate metadata."""
    if isinstance(audio, np.ndarray):
        audio = np.ascontiguousarray(audio, dtype=np.float32)
        if audio.size == 0:
            return _empty_result(language)

    with inference_lock:
        if model is None:
            # The idle timer dropped it; pay the reload here (≈4 s) rather
            # than failing. VtV warms STT at startup and the Mac clients allow
            # 120 s per POST, so both absorb it.
            load_model()
        segments, info = model.transcribe(
            audio,
            language=language or None,
            task="transcribe",  # preserve the spoken language; never translate
            beam_size=beam_size,
            best_of=max(beam_size, 1),
            vad_filter=vad_filter,
            condition_on_previous_text=False,
        )
        # The generator is lazy and reads the whole file/array while iterated,
        # so consume it inside the lock exactly once.
        segment_list = list(segments)

    text = " ".join(seg.text.strip() for seg in segment_list).strip()
    if segment_list:
        no_speech = max(float(seg.no_speech_prob) for seg in segment_list)
        avg_logprob = min(float(seg.avg_logprob) for seg in segment_list)
    else:
        no_speech = 1.0
        avg_logprob = -99.0

    segments_out = [
        {
            "id": seg.id,
            "start": float(seg.start),
            "end": float(seg.end),
            "text": seg.text,
            "avg_logprob": float(seg.avg_logprob),
            "compression_ratio": float(seg.compression_ratio),
            "no_speech_prob": float(seg.no_speech_prob),
            "temperature": float(seg.temperature),
        }
        for seg in segment_list
    ]
    return {
        "text": text,
        "language": info.language,
        "language_probability": float(info.language_probability),
        "duration": float(info.duration),
        "no_speech_prob": no_speech,
        "avg_logprob": avg_logprob,
        "segments": segments_out,
    }


def _empty_result(language: Optional[str]):
    return {
        "text": "",
        "language": language,
        "language_probability": 0.0,
        "duration": 0.0,
        "no_speech_prob": 1.0,
        "avg_logprob": -99.0,
        "segments": [],
    }


def _transcribe_file(path: str, language: Optional[str], beam_size: int,
                     vad_filter: bool):
    return _run(path, language, beam_size, vad_filter)


@app.get("/")
async def root():
    """Health check endpoint."""
    return {
        "status": "running",
        "engine": "faster-whisper",
        "model_loaded": model is not None,
        "model": loaded["model"],
        "device": loaded["device"],
        "compute_type": loaded["compute_type"],
        "gpu_available": gpu_count > 0,
    }


@app.get("/model-info")
async def model_info():
    """Report the active model and compute device."""
    if model is None:
        return {"model_loaded": False}
    return {
        "model_loaded": True,
        "engine": "faster-whisper",
        "device": loaded["device"],
        "model_size": loaded["model"],
        "compute_type": loaded["compute_type"],
    }


@app.post("/transcribe")
async def transcribe_audio(
    audio: UploadFile = File(...),
    language: Optional[str] = Query(None),
    beam_size: int = Query(5, ge=1, le=10),
    vad_filter: bool = Query(False),
):
    """Transcribe an uploaded audio file in its original language.

    The multipart contract is unchanged: field ``audio``. The response keeps
    ``text``, ``language`` and ``segments`` and adds the gate metadata.
    """
    content_type = audio.content_type or ""
    if not (content_type.startswith("audio/") or content_type == "application/octet-stream"):
        raise HTTPException(status_code=400, detail="File must be audio format")

    suffix = os.path.splitext(audio.filename or "")[1] or ".wav"
    tmp_file_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=suffix) as tmp_file:
            tmp_file.write(await audio.read())
            tmp_file_path = tmp_file.name

        result = await asyncio.to_thread(
            _transcribe_file, tmp_file_path, language, beam_size, vad_filter
        )
        return result
    except HTTPException:
        raise
    except Exception as exc:  # noqa: BLE001 - surface a useful 500
        raise HTTPException(
            status_code=500, detail=f"Transcription failed: {exc}"
        ) from exc
    finally:
        if tmp_file_path:
            try:
                os.unlink(tmp_file_path)
            except OSError:
                pass


@app.post("/transcribe/pcm")
async def transcribe_pcm(
    request: Request,
    language: Optional[str] = Query(None),
    fmt: str = Query("f32", alias="format", pattern="^(f32|f16|i16)$"),
    sample_rate: int = Query(16000, ge=8000, le=48000),
    beam_size: int = Query(1, ge=1, le=10),
    vad_filter: bool = Query(False),
):
    """Transcribe a raw mono PCM body, the low-latency path used by VtV.

    ``format=f32`` (default) is little-endian 32-bit float, ``i16`` is
    little-endian 16-bit signed PCM, and ``f16`` is little-endian 16-bit float.
    The sample rate must be 16000: Whisper's frontend is fixed at 16 kHz and
    silently resampling here would hide a client bug.
    """
    if sample_rate != 16000:
        raise HTTPException(
            status_code=400, detail="sample_rate must be 16000 for Whisper"
        )

    body = await request.body()
    if not body:
        return _empty_result(language)

    dtype = {"f32": "<f4", "f16": "<f2", "i16": "<i2"}[fmt]
    itemsize = np.dtype(dtype).itemsize
    if len(body) % itemsize:
        raise HTTPException(
            status_code=400,
            detail=f"Body length {len(body)} is not a multiple of {itemsize}",
        )

    audio = np.frombuffer(body, dtype=dtype)
    if fmt == "i16":
        audio = audio.astype(np.float32) / 32768.0
    else:
        audio = audio.astype(np.float32)
    if audio.size > sample_rate * MAX_PCM_SECONDS:
        raise HTTPException(status_code=400, detail="Audio is longer than 10 minutes")
    if audio.size == 0:
        return _empty_result(language)

    try:
        return await asyncio.to_thread(
            _run, audio, language, beam_size, vad_filter
        )
    except Exception as exc:  # noqa: BLE001 - surface a useful 500
        raise HTTPException(
            status_code=500, detail=f"Transcription failed: {exc}"
        ) from exc


def _systemd_socket_fd() -> Optional[int]:
    """File descriptor from ``voice-stt.socket``, or None when started directly."""
    try:
        if int(os.environ.get("LISTEN_PID", "0")) != os.getpid():
            return None
        if int(os.environ.get("LISTEN_FDS", "0")) < 1:
            return None
    except ValueError:
        return None
    # systemd passes its first listening socket as fd 3.
    return 3


def _make_listener() -> tuple[socket.socket, bool]:
    """Own the listening socket either way, so an idle exit can hand it off."""
    fd = _systemd_socket_fd()
    if fd is not None:
        return socket.socket(fileno=fd), True
    host = os.environ.get("VOICE_HOST", "0.0.0.0")
    port = int(os.environ.get("VOICE_PORT", "8000"))
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind((host, port))
    sock.listen(2048)
    return sock, False


if __name__ == "__main__":
    import uvicorn

    listener, socket_activated = _make_listener()
    host = os.environ.get("VOICE_HOST", "0.0.0.0")
    port = int(os.environ.get("VOICE_PORT", "8000"))
    config = uvicorn.Config(app, host=host, port=port, log_level="info")
    uvicorn.Server(config).run(sockets=[listener])
