#!/usr/bin/env bash
# Create tiny, copyright-free decoder test assets only on CI.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo "CI only" >&2; exit 1; }
out="$1"
mkdir -p "$out"
for spec in 'mp3:libmp3lame' 'm4a:aac' 'flac:flac' 'opus:libopus'; do
  ext="${spec%%:*}"
  codec="${spec#*:}"
  ffmpeg -nostdin -hide_banner -loglevel error -y -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=4' \
    -ac 2 -c:a "$codec" -metadata title="Sonora codec fixture" "$out/tone.$ext"
  test -s "$out/tone.$ext"
done
