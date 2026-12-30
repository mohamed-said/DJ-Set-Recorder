#!/bin/bash
# Runs every test group side by side. No sound is played.
cd "$(dirname "$0")" || exit 1
swift build -c release --product coretests 2>&1 | grep -E 'error|warning' 
[ "${PIPESTATUS[0]}" = 0 ] || exit 1
out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
fail=0; pids=()
groups=(exact long large disk gaps crash unplug health slowstop failedstart lifecycle loudness compare difference live bands meterbank meterspeed profiles midi tracklist cliplog djlink blackhole xone)
for g in "${groups[@]}"; do .build/release/coretests "$g" >"$out/$g" 2>&1 & pids+=($!); done
for i in "${!groups[@]}"; do
  wait "${pids[$i]}" || { fail=1; echo "FAILED: ${groups[$i]}"; }
  cat "$out/${groups[$i]}"
done
[ $fail = 0 ] && echo "All test groups passed."
exit $fail
