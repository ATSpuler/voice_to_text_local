#!/usr/bin/env python3
"""Whisper transcription API for the local voice-to-text client."""

import asyncio
import os
import tempfile
from threading import Lock
from typing import Optional

import torch
import whisper
import uvicorn
from fastapi import FastAPI, File, HTTPException, UploadFile
from fastapi.middleware.cors import CORSMiddleware

app = FastAPI(title="Voice-to-Text Server", version="0.2.0")
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

model: Optional[whisper.Whisper] = None
loaded_model_size: Optional[str] = None
inference_lock = Lock()


def load_whisper_model(model_size: Optional[str] = None):
    """Load Whisper on the requested device, falling back to CPU in auto mode."""
    global model, loaded_model_size
    model_size = model_size or os.environ.get("VOICE_MODEL", "turbo")
    requested_device = os.environ.get("VOICE_DEVICE", "auto").lower()
    if requested_device not in {"auto", "cuda", "cpu"}:
        raise ValueError("VOICE_DEVICE must be auto, cuda, or cpu")

    cuda_available = torch.cuda.is_available()
    if requested_device == "cuda" and not cuda_available:
        raise RuntimeError("VOICE_DEVICE=cuda, but PyTorch cannot access CUDA")
    device = "cuda" if requested_device == "cuda" or (
        requested_device == "auto" and cuda_available
    ) else "cpu"
    print(f"Loading Whisper {model_size} model on {device}...")
    model = whisper.load_model(model_size, device=device)
    loaded_model_size = model_size
    print(f"Model loaded successfully on {device}")
    return model


@app.on_event("startup")
async def startup_event():
    """Load the model before accepting transcription requests."""
    load_whisper_model()


@app.get("/")
async def root():
    """Health check endpoint."""
    return {
        "status": "running",
        "model_loaded": model is not None,
        "model": loaded_model_size,
        "device": str(model.device) if model is not None else "unavailable",
        "gpu_available": torch.cuda.is_available(),
    }


def _transcribe(path: str):
    if model is None:
        raise RuntimeError("Model not loaded")
    with inference_lock:
        # `transcribe`, not `translate`: preserve the language spoken.
        return model.transcribe(path, task="transcribe")


@app.post("/transcribe")
async def transcribe_audio(audio: UploadFile = File(...)):
    """Transcribe an uploaded audio file in its original language."""
    if model is None:
        raise HTTPException(status_code=503, detail="Model not loaded")
    if not (audio.content_type or "").startswith("audio/"):
        raise HTTPException(status_code=400, detail="File must be audio format")

    tmp_file_path = None
    try:
        with tempfile.NamedTemporaryFile(delete=False, suffix=".wav") as tmp_file:
            tmp_file.write(await audio.read())
            tmp_file_path = tmp_file.name

        result = await asyncio.to_thread(_transcribe, tmp_file_path)
        return {
            "text": result["text"].strip(),
            "language": result.get("language", "unknown"),
            "segments": result.get("segments", []),
        }
    except Exception as exc:
        raise HTTPException(
            status_code=500, detail=f"Transcription failed: {exc}"
        ) from exc
    finally:
        if tmp_file_path:
            try:
                os.unlink(tmp_file_path)
            except OSError:
                pass


@app.get("/model-info")
async def model_info():
    """Report the active model and compute device."""
    if model is None:
        return {"model_loaded": False}
    return {
        "model_loaded": True,
        "device": str(model.device),
        "model_size": loaded_model_size,
    }


if __name__ == "__main__":
    uvicorn.run(
        app,
        host=os.environ.get("VOICE_HOST", "0.0.0.0"),
        port=int(os.environ.get("VOICE_PORT", "8000")),
        reload=False,
        workers=1,
    )
