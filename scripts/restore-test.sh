#!/usr/bin/env bash
# End-to-end test of the repo's scripts/video-restore.sh (v3.1) on this computer with a stub upscaler.
# A fresh copy of the script + holes.py is run from a temp folder (the script writes ./logs next to itself).
set -u
T=$(mktemp -d /tmp/restore-test-XXXXXX)
REPO="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$T/script" "$T/tool/models" "$T/in/dramaA" "$T/out"
cp "$REPO/scripts/video-restore.sh" "$T/script/" && cp "$REPO/scripts/holes.py" "$T/script/"
touch "$T/tool/models/realesr-animevideov3-x3.param" "$T/tool/models/upscayl-lite-4x.param"
cat > "$T/stub-re.sh" <<'EOS'
#!/bin/bash
# stub realesrgan-ncnn-vulkan with the same options: scales each frame by -s with lanczos and logs the input size
in=""; out=""; s=4
while [ $# -gt 0 ]; do case "$1" in -i) in="$2"; shift 2;; -o) out="$2"; shift 2;; -s) s="$2"; shift 2;; *) shift;; esac; done
mkdir -p "$out"
for f in "$in"/*.png; do
  [ -f "$T/stub.log" ] && echo "$(ffprobe -v error -show_entries stream=width,height -of csv=p=0 "$f") x$s" >> "$T/stub.log"
  ffmpeg -v error -y -i "$f" -vf "scale=iw*$s:ih*$s:flags=lanczos" "$out/$(basename "${f%.png}").jpg" || exit 1
done
exit 0
EOS
sed -i "s#\$T/#${T}/#g" "$T/stub-re.sh"; chmod +x "$T/stub-re.sh"
mk() { ffmpeg -v error -y -f lavfi -i "testsrc=size=$2:rate=25" -f lavfi -i "sine=frequency=440:sample_rate=44100" -t 3 -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest "$1"; }
mk "$T/in/dramaA/01 - wide.mp4" 640x360
mk "$T/in/dramaA/03 - fourthird.mp4" 640x480
mk "$T/in/dramaA/04 - exists.mp4" 640x360
cp "$T/in/dramaA/01 - wide.mp4" "$T/in/dramaA/02 - bad.mp4"
python3 - "$T/in/dramaA/02 - bad.mp4" <<'EOP'
import sys
p = sys.argv[1]; b = bytearray(open(p, 'rb').read()); s = len(b) // 3
b[s:s + 300 * 1024] = bytes(300 * 1024); open(p, 'wb').write(b)
EOP
echo "not a video" > "$T/in/dramaA/._05 - junk.mp4"
mkdir -p "$T/out/dramaA_fixed"; mk "$T/out/dramaA_fixed/03 - exists.mp4" 320x180
echo "test dir: $T"
echo "=== run 1: defaults for the x3 model (4:3 is pre-upscaled to 854x640 → 1440x1080) ==="
RE_BIN="$T/stub-re.sh" TOOL_DIR="$T/tool" SR_MODEL=realesr-animevideov3-x3 bash "$T/script/video-restore.sh" "$T/in/dramaA" "$T/out" </dev/null 2>&1 | cut -c1-200; echo "exit=${PIPESTATUS[0]}"
echo "--- stub saw (input size x scale) ---"; sort "$T/stub.log" | uniq -c
for f in "$T/out/dramaA_fixed"/*.mp4; do printf '  %s  ' "$(basename "$f")"; ffprobe -v error -select_streams v:0 -show_entries stream=width,height,nb_frames -of csv=p=0 "$f" 2>/dev/null | tr '\n' ' '; ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$f" 2>/dev/null; done
echo "--- leftovers: $(find "$T/out" -name '*.part' | wc -l) .part files; work dirs: $(ls "$T/out/.work" 2>/dev/null | wc -l); logs: $(ls "$T/script/logs" | tr '\n' ' ')"
echo "=== run 2: PRE43_UP=0 on the 4:3 episode alone (native 640x480 → X3, the softer way) ==="
mv "$T/out/dramaA_fixed/03 - fourthird.mp4" "$T/03-default.mp4"; mv "$T/stub.log" "$T/stub1.log"
PRE43_UP=0 RE_BIN="$T/stub-re.sh" TOOL_DIR="$T/tool" SR_MODEL=realesr-animevideov3-x3 bash "$T/script/video-restore.sh" "$T/in/dramaA/03 - fourthird.mp4" "$T/out" </dev/null 2>&1 | cut -c1-200; echo "exit=${PIPESTATUS[0]}"
echo "--- stub saw ---"; sort "$T/stub.log" | uniq -c
printf '  03 - fourthird.mp4  '; ffprobe -v error -select_streams v:0 -show_entries stream=width,height,nb_frames -of csv=p=0 "$T/out/dramaA_fixed/03 - fourthird.mp4" | tr '\n' ' '; echo
echo "=== run 3: x4 default model on the wide episode (scale inferred = 4; 1920x1080) ==="
mv "$T/out/dramaA_fixed/01 - wide.mp4" "$T/01-x3.mp4"; mv "$T/stub.log" "$T/stub2.log"
RE_BIN="$T/stub-re.sh" TOOL_DIR="$T/tool" bash "$T/script/video-restore.sh" "$T/in/dramaA/01 - wide.mp4" "$T/out" </dev/null 2>&1 | cut -c1-200; echo "exit=${PIPESTATUS[0]}"
echo "--- stub saw ---"; sort "$T/stub.log" | uniq -c
printf '  01 - wide.mp4  '; ffprobe -v error -select_streams v:0 -show_entries stream=width,height,nb_frames -of csv=p=0 "$T/out/dramaA_fixed/01 - wide.mp4" | tr '\n' ' '; echo
