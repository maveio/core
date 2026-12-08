#!/bin/sh
set -eu
source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT HUP INT TERM
mkdir "$test_dir/job" "$test_dir/other"
printf private > "$test_dir/other/secret"
cc -O2 -Wall -Wextra -Werror "$source_dir/broker_probe.c" -o "$test_dir/ffmpeg"
AWS_SECRET_ACCESS_KEY=test-only-parent-secret mave-media-broker \
  --scratch "$test_dir/job" -- "$test_dir/ffmpeg" \
  -headers 'Authorization: Bearer test-only-secret' \
  'https://storage.invalid/source?signature=test-only-secret' "$test_dir/other/secret"
ffmpeg -v error -f lavfi -i color=s=32x32:r=25:d=0.4 \
  -f lavfi -i sine=r=48000:d=0.4 -c:v libx264 -c:a aac \
  -movflags frag_keyframe+empty_moov+default_base_moof "$test_dir/job/clip.mp4"
printf "ffconcat version 1.0\nfile '%s'\nduration 0.400000\nfile '%s'\nduration 0.400000\n" \
  "$test_dir/job/clip.mp4" "$test_dir/job/clip.mp4" > "$test_dir/job/input.ffconcat"
mave-media-broker --scratch "$test_dir/job" -- "$(command -v ffmpeg)" \
  -hide_banner -loglevel error -xerror -f concat -safe 0 -i "$test_dir/job/input.ffconcat" \
  -map 0:v:0 -map '0:a?' -c:v copy -c:a aac \
  -af aresample=async=1:min_hard_comp=0.001:first_pts=0 \
  -movflags frag_keyframe+delay_moov+default_base_moof -f mp4 pipe:1 > "$test_dir/joined.mp4"
ffmpeg -v error -xerror -i "$test_dir/joined.mp4" -map 0:v:0 -map 0:a:0 -f null -
python3 "$source_dir/stream_test.py"
