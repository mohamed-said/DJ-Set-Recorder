#!/bin/bash
# Builds the app and puts it in /Applications, restarting it if it was open.
#   ./install.sh              update once
#   ./install.sh --watch      update whenever the source changes (Ctrl-C to stop)
#   ./install.sh --no-restart update, but leave a running app alone
# A running app is never restarted while it is recording.
set -euo pipefail
cd "$(dirname "$0")"

installed="/Applications/Set Recorder.app"
binary="$installed/Contents/MacOS/SetRecorder"

running_pid() { pgrep -f "^$binary" | head -1 || true; }
is_recording() { lsof -p "$1" -Fn 2>/dev/null | grep -i '\.wav$' >/dev/null; }

update() {
    ./build.sh || return 1
    # Copied next to the old one first, so a failed copy leaves the old app working.
    local new="/Applications/.Set Recorder.new.app"
    rm -rf "$new"
    ditto "build/Set Recorder.app" "$new" || return 1
    rm -rf "$installed"
    mv "$new" "$installed" || return 1
    echo "Installed $installed"

    local pid
    pid=$(running_pid)
    [ -n "$pid" ] || return 0
    if [ "${1:-}" = "--no-restart" ]; then
        echo "The app is still running the old version. Quit and reopen it when you like."
    elif is_recording "$pid"; then
        echo "The app is RECORDING, so it was not restarted. Quit and reopen it after your set."
    else
        kill "$pid"
        for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
        open "$installed"
        echo "Restarted the app."
    fi
}

fingerprint() { find Sources Package.swift build.sh -type f ! -name '.*' -exec stat -f '%m %z %N' {} + | sort | shasum; }

case "${1:-}" in
    "" | --no-restart) update "${1:-}" ;;
    --watch)
        echo "Watching for changes. Press Ctrl-C to stop."
        done_with=""
        while true; do
            now=$(fingerprint)
            if [ "$now" != "$done_with" ]; then
                sleep 10 # let a burst of edits finish
                [ "$now" = "$(fingerprint)" ] || continue
                update || echo "Build failed; the installed app is unchanged."
                done_with=$now
            fi
            sleep 2
        done ;;
    *) echo "usage: ./install.sh [--watch | --no-restart]"; exit 2 ;;
esac
