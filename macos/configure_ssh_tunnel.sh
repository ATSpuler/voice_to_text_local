#!/bin/bash

set -euo pipefail

DOMAIN="com.local.voicetotext"

if [ "${1:-}" = "--disable" ] && [ "$#" -eq 1 ]; then
    defaults write "${DOMAIN}" VoiceToText.sshTunnelEnabled -bool false
    echo "Managed SSH tunnel disabled. Relaunch Voice to Text."
    exit 0
fi

if [ "$#" -lt 3 ] || [ "$#" -gt 5 ]; then
    echo "Usage: $0 JUMP_USER@HOST DESTINATION_USER@HOST REMOTE_PROJECT_PATH [LOCAL_PORT] [REMOTE_PORT]" >&2
    echo "       $0 --disable" >&2
    exit 64
fi

JUMP_TARGET="$1"
DESTINATION_TARGET="$2"
REMOTE_PROJECT_PATH="$3"
LOCAL_PORT="${4:-18000}"
REMOTE_PORT="${5:-8000}"

case "${LOCAL_PORT}:${REMOTE_PORT}" in
    *[!0-9:]*|:|*:)
        echo "Ports must be numeric." >&2
        exit 64
        ;;
esac

defaults write "${DOMAIN}" VoiceToText.sshJumpTarget -string "${JUMP_TARGET}"
defaults write "${DOMAIN}" VoiceToText.sshDestinationTarget -string "${DESTINATION_TARGET}"
defaults write "${DOMAIN}" VoiceToText.sshRemoteProjectPath -string "${REMOTE_PROJECT_PATH}"
defaults write "${DOMAIN}" VoiceToText.sshLocalPort -int "${LOCAL_PORT}"
defaults write "${DOMAIN}" VoiceToText.sshRemotePort -int "${REMOTE_PORT}"
defaults write "${DOMAIN}" VoiceToText.sshTunnelEnabled -bool true

echo "Managed SSH tunnel configured. Relaunch Voice to Text."
