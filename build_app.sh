#!/bin/bash
# build_app.sh - Build VoiceToText.app using osacompile for reliable Spotlight indexing
# Hand-built .app bundles get deprioritized by Spotlight over time because they lack
# a proper code signature. osacompile produces a signed AppleScript app that macOS trusts.
# Idempotent: safe to run multiple times.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${HOME}/Applications"
INSTALLED_APP="${INSTALL_DIR}/VoiceToText.app"

echo "=== Building VoiceToText.app ==="

# 1. Create ~/Applications if needed
mkdir -p "$INSTALL_DIR"

# 2. Remove old version
rm -rf "$INSTALLED_APP"

# 3. Compile AppleScript into a proper .app bundle (signed by osacompile)
osacompile -o "$INSTALLED_APP" <<'APPLESCRIPT'
on run
	set projectDir to "/Users/Adan/scratch/voice_to_text_local"
	set envPath to "/Users/Adan/miniforge3/envs/py25/bin:/Users/Adan/.nix-profile/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
	set condaPrefix to "/Users/Adan/miniforge3/envs/py25"

	tell application "Terminal"
		activate
		set w to do script "export PATH='" & envPath & "'; export CONDA_PREFIX='" & condaPrefix & "'; cd '" & projectDir & "' && bash start_voice_system.sh; exit"
	end tell

	-- Wait for the script to finish then close the window
	repeat
		delay 2
		tell application "Terminal"
			if not busy of w then
				close w
				if (count of windows) is 0 then quit
				exit repeat
			end if
		end tell
	end repeat
end run
APPLESCRIPT

echo "  Compiled with osacompile"

# 4. Clear Gatekeeper quarantine attribute
xattr -cr "$INSTALLED_APP" 2>/dev/null || true
echo "  Cleared quarantine attributes"

# 5. Register with Launch Services for Spotlight
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$INSTALLED_APP"
    echo "  Registered with Launch Services"
else
    echo "  WARNING: lsregister not found, Spotlight may take a moment to index"
fi

# 6. Touch the bundle to trigger re-indexing
touch "$INSTALLED_APP"
echo "  Touched bundle for re-indexing"

echo ""
echo "Done! Try Cmd+Space -> type 'VoiceToText'"
echo ""
echo "To rebuild after editing: ./build_app.sh"
