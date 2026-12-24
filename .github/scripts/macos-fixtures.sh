#!/bin/sh
# Small deterministic video fixtures generated on the runner.
set -eu
mkdir -p "$1"
cd "$1"

encode() { ffmpeg -nostdin -hide_banner -loglevel error -y "$@"; }
encode -f lavfi -i "color=c=blue:s=320x180:r=24:d=5[b];color=c=0x00ff00:s=320x180:r=24:d=5[g];color=c=red:s=320x180:r=24:d=20[r];[b][g][r]concat=n=3:v=1:a=0" \
    -an -c:v libx264 -threads 2 -pix_fmt yuv420p -movflags +faststart sample.mp4
encode -i sample.mp4 -map 0:v -c copy 02-h264.mkv
encode -f lavfi -i "testsrc2=size=320x180:rate=24:duration=4" -an \
    -c:v libvpx-vp9 -deadline realtime -cpu-used 6 -threads 2 03-vp9.webm
encode -i sample.mp4 -t 8 -map 0:v -c copy -f mpegts transport.mkv
encode -f lavfi -i "testsrc2=size=320x180:rate=24:duration=3" -f lavfi -i anullsrc=r=48000:cl=mono \
    -map 0:v -map 1:a -t 6 -c:v libvpx-vp9 -deadline realtime -cpu-used 6 -threads 2 -c:a libopus audio-tail.webm

mkdir -p long
encode -stream_loop -1 -i sample.mp4 -t 1200 -map 0:v -c copy long/long-h264.mp4
encode -i long/long-h264.mp4 -map 0:v -c copy long/long-h264.mkv
encode -stream_loop -1 -i 03-vp9.webm -t 1200 -map 0:v -c copy long/long-vp9.webm
