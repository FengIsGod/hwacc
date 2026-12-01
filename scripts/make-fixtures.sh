#!/usr/bin/env bash
# Generate small AV1 IVF test fixtures (not committed). Runs in CI.
set -euo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)/HWCore/Tests/HWCoreTests/Fixtures"
mkdir -p "$D"
enc() { # name pix_fmt
  ffmpeg -y -hide_banner -loglevel error -f lavfi -i testsrc2=size=128x72:rate=60 \
    -frames:v 10 -c:v libsvtav1 -preset 12 -g 5 -pix_fmt "$2" -f ivf "$D/$1.ivf"
  echo "== $1.ivf"
  ffprobe -v error -show_entries stream=codec_name,profile,level,width,height,pix_fmt,r_frame_rate,nb_frames \
    -count_frames -of compact "$D/$1.ivf"
}
enc av1_8bit yuv420p
enc av1_10bit yuv420p10le
