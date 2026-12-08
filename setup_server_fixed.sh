#!/usr/bin/env bash
# Set up the server environment without changing the system NVIDIA driver.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if ! command -v nvidia-smi >/dev/null 2>&1 || ! nvidia-smi >/dev/null 2>&1; then
    echo "NVIDIA driver/GPU is not available to this server. Fix that before installing the GPU environment." >&2
    exit 1
fi
if ! command -v uv >/dev/null 2>&1; then
    echo "uv is required. Install uv, then rerun this script." >&2
    exit 1
fi

# pyproject.toml pins PyTorch 2.7.1+cu126, compatible with this server's
# NVIDIA 560 driver. uv creates the project-local .venv using .python-version.
uv sync --extra server

.venv/bin/python - <<'PY'
import ctranslate2
import torch
import whisper

print(f"PyTorch: {torch.__version__}")
print(f"PyTorch CUDA runtime: {torch.version.cuda}")
print(f"CUDA available: {torch.cuda.is_available()}")
if not torch.cuda.is_available():
    raise SystemExit("PyTorch cannot access CUDA; see the driver/runtime versions above.")
print(f"GPU: {torch.cuda.get_device_name(0)}")
print(f"Whisper (rollback): {whisper.__file__}")
print(f"CTranslate2: {ctranslate2.__version__}")
print(f"CTranslate2 CUDA devices: {ctranslate2.get_cuda_device_count()}")
if ctranslate2.get_cuda_device_count() < 1:
    raise SystemExit("CTranslate2 cannot access CUDA; the active server needs it.")
PY

echo
echo "Server environment ready. Start it with:"
echo "  cd '$SCRIPT_DIR'"
echo "  .venv/bin/python server.py"
