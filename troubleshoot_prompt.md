# Voice-to-Text Troubleshooting Prompt

Paste this into Claude Code when the system stops working or won't start.

---

The voice-to-text system has stopped working. Please troubleshoot it end to end.

## System overview
- **Client (Mac)**: runs `client_simple_toggle.py` via conda env `py25`
- **Server (Ubuntu GPU)**: RTX 3060, Tailscale IP `100.107.71.56:8000`, runs `server.py` from `~/voice_to_text_local`
- **Remote virtualenv**: the launcher now checks these in order: `.venv`, `venv`, `env`, `.env`
- **Launcher**: `~/Applications/VoiceToText.app` built with `./build_app.sh`, launched via Spotlight (`Cmd+Space → VoiceToText`)
- **Startup script**: `start_voice_system.sh` — SSHs to server, starts it in remote tmux session `voice_server`, waits for successful HTTP readiness from `GET /`, then starts the client in local tmux session `voice_client`
- **Hotkeys** (via Hammerspoon): `Cmd+Shift+L` toggle recording, `Cmd+Shift+S` status

## Check in this order

1. **Tailscale**: is `100.107.71.56` reachable? Run `tailscale status` and `ping 100.107.71.56`
2. **HTTP readiness**: do not rely on a raw port-open check. Run `curl http://100.107.71.56:8000/` and expect a successful JSON response from FastAPI
3. **Startup log**: check `logs/` for the latest `startup_*.log`. If the bundled app failed early, this log may be more useful than tmux because the launcher can clean up failed sessions
4. **Server process**: SSH in and check — `ssh al@100.107.71.56 "tmux ls"` and `ssh al@100.107.71.56 "tmux attach -t voice_server"`
   If the session is missing after a failed launch, that does not prove the server never tried to start; read the latest startup log first
5. **Client tmux**: is the client running? Run `tmux ls` and `tmux attach -t voice_client`
6. **Spotlight app**: does `mdfind "kMDItemDisplayName == 'VoiceToText'"` find it? If not, rebuild with `./build_app.sh`

## Quick fixes
- Server not running manually → SSH in, `cd ~/voice_to_text_local`, activate the first env that exists from `.venv`, `venv`, `env`, `.env`, then run `python server.py`
- Server readiness unclear → run `curl http://100.107.71.56:8000/`; if the port is open but this fails, FastAPI may still be loading Whisper or may have crashed during startup
- Client not running → `python client_simple_toggle.py`
- Spotlight not finding app → `./build_app.sh`
- Bundled app failed to launch cleanly → inspect the newest `logs/startup_*.log` before assuming SSH or tmux is the root cause
- Full restart → `./start_voice_system.sh`
- Stop everything → `./stop_voice_system.sh`
