#!/bin/bash

# Voice-to-Text System Stop Script
# Gracefully stops both client and server

set -euo pipefail

# Configuration
SERVER_HOST="${VOICE_SERVER_HOST:-100.81.151.98}"
SERVER_USER="${VOICE_SERVER_USER:-mmurua}"
CLIENT_SESSION="voice_client"
SERVER_SESSION="voice_server"
NATIVE_SERVER_SESSION="voice_server_native"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "[INFO] $*"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

log_info "Stopping Voice-to-Text System..."

# Stop client
if tmux has-session -t "${CLIENT_SESSION}" 2>/dev/null; then
    tmux kill-session -t "${CLIENT_SESSION}"
    log_success "Client session stopped"
else
    log_warn "Client session not found"
fi

# The shared service is systemd-managed. Stop the socket first so it cannot
# wake the service again, then the service itself. Stopping only the service
# would leave the socket listening and the next probe would start it again.
if ssh "${SERVER_USER}@${SERVER_HOST}" \
    'XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user stop voice-stt.socket voice-stt.service' 2>/dev/null; then
    log_success "voice-stt.socket and voice-stt.service stopped"
fi

# Stop only this project's two known tmux sessions.  Do not match or kill
# unrelated Python/GPU processes on the shared server.
server_stopped=false
for session in "${SERVER_SESSION}" "${NATIVE_SERVER_SESSION}"; do
    if ssh "${SERVER_USER}@${SERVER_HOST}" "tmux has-session -t ${session} 2>/dev/null"; then
        ssh "${SERVER_USER}@${SERVER_HOST}" "tmux kill-session -t ${session}"
        log_success "Server session '${session}' stopped"
        server_stopped=true
    fi
done

if [ "${server_stopped}" = false ]; then
    log_warn "Server sessions not found"
fi

log_success "Voice-to-Text System stopped"
