#!/bin/bash
# 超分流程效果对比（静帧 + 动态样片）—— 换片源类型或换模型时，先跑它看效果再开整批
# 对一个片源文件夹里的第一个视频，用几种流程各做一遍，全部带上成片同样的收尾滤镜，结果落在 <输出目录>：
#   stills/out_<流程>_<帧号>.png   5 帧（片长的 10% 30% 50% 70% 90% 处）
#   clips/clip_<流程>.mp4          一段 CLIP_LEN 秒的样片（默认片头 60 秒起 12 秒）
# 流程：
#   plain    普通放大（lanczos，不加 AI）                        基线
#   native   清洗后按原尺寸超分（16:9 的 854x480、4:3 的 640x480）   ← 2026-11 批次 16:9 用的
#   up854    清洗后先 lanczos 放大到 854x(按比例的高) 再超分        ← 2026-12 对比里 4:3 的推荐流程
#   up960    清洗后先放大到 960x(按比例的高) 再超分                最锐，高对比边缘略有白边
#   x4       清洗后按原尺寸用 upscayl-lite-4x 超分（-s 4）
#   nodenoise 不做去块去噪，按原尺寸超分
# 用法:   ./scripts/ab-compare.sh <片源文件夹> <输出目录> [流程 ...]
# 环境:   RE_BIN(默认 PATH 里的 realesrgan-ncnn-vulkan)  MODELS_DIR(默认 RE_BIN 旁的 models/)
#         SR_MODEL(默认 realesr-animevideov3-x3)  SR_SCALE(默认按模型名推断)  X4_MODEL(默认 upscayl-lite-4x)
#         CRF(默认 20)  NOISE_S(默认 2)  CLIP_AT(默认 60 秒)  CLIP_LEN(默认 12 秒)
set -uo pipefail
SRC="${1:?Usage: ab-compare.sh <source folder> <out dir> [variants...]}"
O="${2:?Usage: ab-compare.sh <source folder> <out dir> [variants...]}"
shift 2
VARIANTS="$*"; [ -n "$VARIANTS" ] || VARIANTS="plain native up854 up960 x4 nodenoise"
RE_BIN="${RE_BIN:-$(command -v realesrgan-ncnn-vulkan 2>/dev/null || true)}"
[ -n "$RE_BIN" ] && [ -x "$RE_BIN" ] || { echo "ERROR: realesrgan-ncnn-vulkan not found (set RE_BIN)"; exit 1; }
SR_MODEL="${SR_MODEL:-realesr-animevideov3-x3}"
SR_SCALE="${SR_SCALE:-}"; [ -n "$SR_SCALE" ] || { case "$SR_MODEL" in *-x2) SR_SCALE=2 ;; *-x3) SR_SCALE=3 ;; *) SR_SCALE=4 ;; esac; }
X4_MODEL="${X4_MODEL:-upscayl-lite-4x}"
MODELS_DIR="${MODELS_DIR:-${RE_BIN%/*}/models}"
[ -f "$MODELS_DIR/$SR_MODEL.param" ] && [ -f "$MODELS_DIR/$X4_MODEL.param" ] || { echo "ERROR: models not found in $MODELS_DIR"; exit 1; }
mkdir -p "$O/stills" "$O/clips"
W="$O/.work"
f=$(ls "$SRC"/*.mp4 "$SRC"/*.mkv "$SRC"/*.mov 2>/dev/null | grep -v '/\._' | head -n 1)
[ -n "$f" ] || { echo "ERROR: no video in $SRC"; exit 1; }
DUR=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$f")
FPS=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$f")
ffprobe -v error -select_streams v:0 -show_entries stream=width,height,r_frame_rate,bit_rate -of default=nw=1:nk=1 "$f" | tr '\n' ' '; echo "(duration ${DUR}s)  $f"
PRE="deblock=filter=weak,hqdn3d=1.5:1.5:4:4"
POST="scale=1920:1080:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos,noise=alls=${NOISE_S:-2}:allf=t"   # 与成片相同的收尾
echo "model $SR_MODEL x$SR_SCALE | x4 model $X4_MODEL | crf ${CRF:-20} | variants: $VARIANTS" | tee "$O/info.txt"
want() { case " $VARIANTS " in *" $1 "*) return 0 ;; esac; return 1; }
# 每种流程的输入帧滤镜（清洗 + 可选的预放大）
in_filter() { # variant → writes the -vf string to stdout
  case $1 in
    plain|native|x4) echo "$PRE" ;;
    nodenoise) echo "null" ;;
    up854) echo "$PRE,scale=854:-4:flags=lanczos" ;;     # -4: 高度自动、偶数
    up960) echo "$PRE,scale=960:-4:flags=lanczos" ;;
  esac
}
# ① 静帧
i=0
for frac in 0.1 0.3 0.5 0.7 0.9; do
  i=$((i+1)); t=$(awk -v d="$DUR" -v x="$frac" 'BEGIN{printf "%d", d*x}')
  for v in $VARIANTS; do
    rm -rf "$W"; mkdir -p "$W/in" "$W/sr"
    ffmpeg -v error -y -ss "$t" -i "$f" -frames:v 1 -vf "$(in_filter "$v")" "$W/in/f.png"
    if [ "$v" = plain ]; then
      ffmpeg -v error -y -i "$W/in/f.png" -vf "$POST" "$O/stills/out_${v}_${i}.png"
    else
      case $v in x4) m="$X4_MODEL"; s=4 ;; *) m="$SR_MODEL"; s="$SR_SCALE" ;; esac
      "$RE_BIN" -i "$W/in" -o "$W/sr" -m "$MODELS_DIR" -n "$m" -s "$s" -t 0 -f png -j 2:2:4 >/dev/null 2>&1 || echo "  RE failed on $v frame $i"
      ffmpeg -v error -y -i "$W/sr/f.png" -vf "$POST" "$O/stills/out_${v}_${i}.png"
    fi
  done
  echo "still $i/5 done ($(ls "$O/stills" | wc -l) images)"
done
# ② 动态样片（plain native up854 up960 四种；x4 和 nodenoise 只出静帧）
for v in $VARIANTS; do
  case $v in plain|native|up854|up960) ;; *) continue ;; esac
  rm -rf "$W"; mkdir -p "$W/in" "$W/sr"
  ffmpeg -v error -y -ss "${CLIP_AT:-60}" -t "${CLIP_LEN:-12}" -i "$f" -vf "$(in_filter "$v")" -start_number 0 "$W/in/%06d.png"
  n=$(ls "$W/in" | wc -l); t0=$(date +%s)
  if [ "$v" = plain ]; then
    for p in "$W"/in/*.png; do ffmpeg -v error -y -i "$p" -vf "$POST" "$W/sr/$(basename "${p%.png}").jpg"; done
  else
    "$RE_BIN" -i "$W/in" -o "$W/sr" -m "$MODELS_DIR" -n "$SR_MODEL" -s "$SR_SCALE" -t 0 -f jpg -j 2:2:4 >/dev/null 2>&1 || echo "  RE failed on clip $v"
  fi
  echo "clip $v: $(ls "$W/sr" | wc -l) of $n frames in $(( $(date +%s) - t0 )) s"
  ffmpeg -v error -y -framerate "$FPS" -i "$W/sr/%06d.jpg" -ss "${CLIP_AT:-60}" -t "${CLIP_LEN:-12}" -i "$f" -vf "$POST" \
    -map 0:v -map 1:a? -c:v libx264 -crf "${CRF:-20}" -preset medium -pix_fmt yuv420p -c:a copy -movflags +faststart "$O/clips/clip_$v.mp4"
done
rm -rf "$W"
echo "=== done: $(ls "$O/stills" | wc -l) stills in $O/stills, $(ls "$O/clips" | wc -l) clips in $O/clips ==="
