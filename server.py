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
import os
import tempfile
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


@asynccontextmanager
async def lifespan(_app: FastAPI):
    load_model()
    yield


app = FastAPI(title="Shared Whisper STT", version="0.3.0", lifespan=lifespan)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


def _run(
    audio,
    language: Optional[str],
    beam_size: int,
    vad_filter: bool,
):
    """Transcribe one clip and return text, language and gate metadata."""
    if model is None:
        raise RuntimeError("Model not loaded")

    if isinstance(audio, np.ndarray):
        audio = np.ascontiguousarray(audio, dtype=np.float32)
        if audio.size == 0:
            return _empty_result(language)

    with inference_lock:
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
    if model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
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
    if model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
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


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(
        app,
        host=os.environ.get("VOICE_HOST", "0.0.0.0"),
        port=int(os.environ.get("VOICE_PORT", "8000")),
        reload=False,
        workers=1,
    )
