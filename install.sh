#!/bin/bash
# Builds the app and puts it in /Applications, restarting it if it was open.
#   ./install.sh              update once
#   ./install.sh --watch      update whenever the source changes (Ctrl-C to stop)
#   ./install.sh --no-restart update, unless the app is open
# The app is never replaced and left running: macOS then takes away its local network
# access, and track names stop arriving. While it is recording it isn't touched at all.
set -euo pipefail
cd "$(dirname "$0")"

installed="/Applications/Set Recorder.app"
binary="$installed/Contents/MacOS/SetRecorder"

running_pid() { pgrep -f "^$binary" | head -1 || true; }
is_recording() { lsof -p "$1" -Fn 2>/dev/null | grep -i '\.wav$' >/dev/null; }

update() {
    local pid
    pid=$(running_pid)
    # Checked before building: a second copy of the app on the disk could confuse macOS too.
    if [ -n "$pid" ] && is_recording "$pid"; then
        echo "NOT installed: the app is recording. Run ./install.sh after your set."
        return 0
    elif [ -n "$pid" ] && [ "${1:-}" = "--no-restart" ]; then
        echo "NOT installed: the app is open. Quit it and run this again, or run ./install.sh to restart it."
        return 0
    fi
    ./build.sh || return 1
    pid=$(running_pid)
    if [ -n "$pid" ] && { [ "${1:-}" = "--no-restart" ] || is_recording "$pid"; }; then
        echo "NOT installed: the app was opened or started recording meanwhile. Try again later."
        return 0
    fi
    # Copied next to the old one first, so a failed copy leaves the old app working.
    local new="/Applications/.Set Recorder.new.app"
    rm -rf "$new"
    ditto "build/Set Recorder.app" "$new" || return 1
    rm -rf "$installed"
    mv "$new" "$installed" || return 1
    echo "Installed $installed"

    [ -n "$pid" ] || return 0
    # The answer may have changed during the copy.
    if is_recording "$pid"; then
        echo "The app started RECORDING meanwhile, so it was not restarted. Reopen it after your set."
        return 0
    fi
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    open "$installed"
    echo "Restarted the app."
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
                pid=$(running_pid)
                if [ -n "$pid" ] && is_recording "$pid"; then continue; fi # install after the set
                update || echo "Build failed; the installed app is unchanged."
                done_with=$now
            fi
            sleep 2
        done ;;
    *) echo "usage: ./install.sh [--watch | --no-restart]"; exit 2 ;;
esac
