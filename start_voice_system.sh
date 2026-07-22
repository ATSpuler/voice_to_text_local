#!/bin/bash

# Voice-to-Text System Startup Script
# Production-ready version with proper error handling and logging

set -euo pipefail  # Exit on error, undefined vars, pipe failures

# Configuration
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${SCRIPT_DIR}/logs"
LOG_FILE="${LOG_DIR}/startup_$(date +%Y%m%d_%H%M%S).log"
SERVER_HOST="100.107.71.56"
SERVER_PORT="8000"
SERVER_URL="http://${SERVER_HOST}:${SERVER_PORT}/"
SERVER_USER="al"
SERVER_PATH="voice_to_text_local"
CLIENT_SESSION="voice_client"
SERVER_SESSION="voice_server"
MAX_RETRIES=60
RETRY_INTERVAL=2
HTTP_TIMEOUT=5
REMOTE_LOG_LINES=200
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=5)

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Logging function
log() {
    local level="$1"
    shift
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo -e "${timestamp} [${level}] ${message}" | tee -a "${LOG_FILE}"
}

log_info() { log "INFO" "$@"; }
log_warn() { log "WARN" "$@"; }
log_error() { log "ERROR" "$@"; }
log_success() { log "SUCCESS" "$@"; }

# Cleanup helper
cleanup_sessions() {
    tmux has-session -t "${CLIENT_SESSION}" 2>/dev/null && tmux kill-session -t "${CLIENT_SESSION}"
    ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "tmux has-session -t ${SERVER_SESSION} 2>/dev/null && tmux kill-session -t ${SERVER_SESSION}" 2>/dev/null || true
}

fetch_remote_server_logs() {
    log_info "Remote '${SERVER_SESSION}' tmux output:"

    if ! ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "tmux has-session -t ${SERVER_SESSION} 2>/dev/null"; then
        log_warn "Remote tmux session '${SERVER_SESSION}' is not running"
        return 0
    fi

    ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "tmux capture-pane -t ${SERVER_SESSION} -p -S -${REMOTE_LOG_LINES}" 2>&1 | tee -a "${LOG_FILE}" || log_warn "Could not fetch remote tmux output"
}

fail_startup() {
    local reason="$1"
    local include_remote_logs="${2:-false}"

    log_error "${reason}"

    if [ "${include_remote_logs}" = "true" ]; then
        fetch_remote_server_logs
    fi

    cleanup_sessions
    exit 1
}

# Create log directory
mkdir -p "${LOG_DIR}"

log_info "Starting Voice-to-Text System..."
log_info "Script directory: ${SCRIPT_DIR}"
log_info "Log file: ${LOG_FILE}"

# Check prerequisites
check_prerequisites() {
    log_info "Checking prerequisites..."

    # Check if tmux is available
    if ! command -v tmux >/dev/null 2>&1; then
        fail_startup "tmux is not installed or not in PATH"
    fi

    # Check if curl is available for HTTP readiness probing
    if ! command -v curl >/dev/null 2>&1; then
        fail_startup "curl is not installed or not in PATH"
    fi

    # Check SSH connectivity
    if ! ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "echo 'SSH connection test'" >/dev/null 2>&1; then
        fail_startup "SSH failure: cannot connect to ${SERVER_USER}@${SERVER_HOST}. Check SSH configuration and reachability."
    fi

    if ! ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "command -v bash >/dev/null 2>&1 && command -v tmux >/dev/null 2>&1"; then
        fail_startup "Remote startup requirements missing on ${SERVER_HOST}: expected both 'bash' and 'tmux' in PATH."
    fi

    log_success "Prerequisites check passed"
}

build_remote_start_script() {
    cat <<EOF
set -euo pipefail
cd $(printf '%q' "${SERVER_PATH}")

env_candidates=(.venv venv env .env)
activate_path=""
for candidate in "\${env_candidates[@]}"; do
    if [ -f "\${candidate}/bin/activate" ]; then
        activate_path="\${candidate}/bin/activate"
        break
    fi
done

if [ -z "\${activate_path}" ]; then
    echo "ERROR: Missing remote virtualenv in \$(pwd). Checked: .venv, venv, env, .env" >&2
    exit 42
fi

tmux kill-session -t $(printf '%q' "${SERVER_SESSION}") 2>/dev/null || true

tmux new-session -d -s $(printf '%q' "${SERVER_SESSION}") -c "\$(pwd)" || exit 43
tmux set-option -t $(printf '%q' "${SERVER_SESSION}") remain-on-exit on >/dev/null

server_command=\$(printf 'cd %q && source %q && echo %q && python server.py' "\$(pwd)" "\${activate_path}" "Using remote virtualenv: \${activate_path}")
tmux send-keys -t $(printf '%q' "${SERVER_SESSION}") "bash -lc \$(printf '%q' "\${server_command}")" Enter || exit 43
sleep 1
tmux has-session -t $(printf '%q' "${SERVER_SESSION}") || exit 44
tmux list-panes -t $(printf '%q' "${SERVER_SESSION}") -F '#{pane_dead}' | grep -qx '0' || exit 45
EOF
}

remote_session_exists() {
    ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "tmux has-session -t ${SERVER_SESSION} 2>/dev/null" >/dev/null 2>&1
}

remote_session_dead() {
    ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "tmux list-panes -t ${SERVER_SESSION} -F '#{pane_dead}' 2>/dev/null | grep -qx '1'" >/dev/null 2>&1
}

# Start server on remote machine
start_server() {
    log_info "Starting server on ${SERVER_HOST}..."
    local remote_script
    local ssh_output
    local ssh_status

    remote_script="$(build_remote_start_script)"

    set +e
    ssh_output=$(ssh "${SSH_OPTS[@]}" "${SERVER_USER}@${SERVER_HOST}" "bash -lc $(printf '%q' "${remote_script}")" 2>&1)
    ssh_status=$?
    set -e

    if [ "${ssh_status}" -ne 0 ]; then
        case "${ssh_status}" in
            42)
                fail_startup "Missing remote virtualenv under ${SERVER_PATH}. Checked .venv, venv, env, and .env." false
                ;;
            43)
                log_error "tmux startup failure on ${SERVER_HOST}:"
                printf '%s\n' "${ssh_output}" | tee -a "${LOG_FILE}"
                fail_startup "Remote tmux session '${SERVER_SESSION}' could not be created." true
                ;;
            44)
                log_error "tmux startup failure on ${SERVER_HOST}:"
                printf '%s\n' "${ssh_output}" | tee -a "${LOG_FILE}"
                fail_startup "Remote tmux session '${SERVER_SESSION}' disappeared immediately after startup." true
                ;;
            45)
                log_error "Remote server command exited immediately on ${SERVER_HOST}:"
                printf '%s\n' "${ssh_output}" | tee -a "${LOG_FILE}"
                fail_startup "Server crash: remote startup command exited before the launcher could begin readiness checks." true
                ;;
            *)
                log_error "SSH/tmux launch output:"
                printf '%s\n' "${ssh_output}" | tee -a "${LOG_FILE}"
                fail_startup "SSH failure while launching remote server on ${SERVER_HOST}." false
                ;;
        esac
    fi

    if [ -n "${ssh_output}" ]; then
        printf '%s\n' "${ssh_output}" | tee -a "${LOG_FILE}"
    fi

    log_success "Server session started"
}

# Wait for server to be ready
wait_for_server() {
    log_info "Waiting for HTTP readiness from ${SERVER_URL}..."

    local retry_count=0

    while [ $retry_count -lt $MAX_RETRIES ]; do
        if curl --silent --show-error --fail --max-time "${HTTP_TIMEOUT}" "${SERVER_URL}" >/dev/null 2>&1; then
            log_success "Server passed HTTP readiness probe"
            return 0
        fi

        if ! remote_session_exists; then
            fail_startup "Server crash: remote tmux session '${SERVER_SESSION}' exited before ${SERVER_URL} became ready." true
        fi

        if remote_session_dead; then
            fail_startup "Server crash: remote tmux pane exited before ${SERVER_URL} became ready." true
        fi

        retry_count=$((retry_count + 1))
        log_info "HTTP probe not ready yet (${retry_count}/${MAX_RETRIES}); retrying in ${RETRY_INTERVAL}s"
        sleep $RETRY_INTERVAL
    done

    fail_startup "Readiness timeout: ${SERVER_URL} did not return a successful HTTP response within $(($MAX_RETRIES * $RETRY_INTERVAL)) seconds. The server may still be loading the model or be stuck during startup." true
}

# Start client
start_client() {
    log_info "Starting client..."

    # Kill existing client session if it exists
    tmux has-session -t "${CLIENT_SESSION}" 2>/dev/null && tmux kill-session -t "${CLIENT_SESSION}"

    # Check if we're in the right directory
    if [ ! -f "${SCRIPT_DIR}/client_simple_toggle.py" ]; then
        fail_startup "client_simple_toggle.py not found in ${SCRIPT_DIR}"
    fi

    local client_command="cd $(printf '%q' "${SCRIPT_DIR}") && exec python client_simple_toggle.py"

    for candidate in .venv venv env .env; do
        if [ -f "${SCRIPT_DIR}/${candidate}/bin/activate" ]; then
            client_command="cd $(printf '%q' "${SCRIPT_DIR}") && source $(printf '%q' "${SCRIPT_DIR}/${candidate}/bin/activate") && exec python client_simple_toggle.py"
            break
        fi
    done

    if ! tmux new-session -d -s "${CLIENT_SESSION}" -c "${SCRIPT_DIR}" "bash -lc $(printf '%q' "${client_command}")"; then
        fail_startup "Local tmux startup failure: could not start client session '${CLIENT_SESSION}'."
    fi

    sleep 1
    if ! tmux has-session -t "${CLIENT_SESSION}" 2>/dev/null; then
        fail_startup "Local client crash: tmux session '${CLIENT_SESSION}' exited immediately after launch."
    fi

    log_success "Client started in tmux session '${CLIENT_SESSION}'"
}

# Show status
show_status() {
    echo
    log_info "System Status:"
    echo -e "  ${GREEN}✓${NC} Server running on ${SERVER_HOST}:${SERVER_PORT}"
    echo -e "  ${GREEN}✓${NC} Client running in tmux session '${CLIENT_SESSION}'"
    echo
    echo "Commands:"
    echo "  View client: tmux attach-session -t ${CLIENT_SESSION}"
    echo "  View server logs: ssh ${SERVER_USER}@${SERVER_HOST} 'tmux attach-session -t ${SERVER_SESSION}'"
    echo "  Stop system: ./stop_voice_system.sh"
    echo
    log_success "Voice-to-Text System started successfully!"
}

# Main execution
main() {
    check_prerequisites
    start_server
    wait_for_server
    start_client
    show_status
}

# Run main function
main "$@"
