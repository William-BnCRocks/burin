#!/usr/bin/env bash
set -euo pipefail

zig build synth -Doptimize=ReleaseFast
zig build orbital -Doptimize=ReleaseFast
zig build physics -Doptimize=ReleaseFast

for pair in \
  "frames_synth:synth_cockpit" \
  "frames_orbital:orbital_mission" \
  "frames_physics:fluid_physics_lab"; do
  dir="${pair%%:*}"
  name="${pair##*:}"
  ffmpeg -y -framerate 30 -i "demo/${dir}/frame_%03d.png" \
    -c:v libx264 -pix_fmt yuv420p -crf 18 "demo/${name}.mp4" -loglevel error
  ffmpeg -y -framerate 30 -i "demo/${dir}/frame_%03d.png" \
    -vf "fps=24,scale=640:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128[p];[s1][p]paletteuse=dither=bayer" \
    "demo/${name}.gif" -loglevel error
done

echo "Rendered MP4 videos and looping GIFs to demo/"
