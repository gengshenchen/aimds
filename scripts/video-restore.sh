#!/bin/bash
# 老视频 AI 修复流水线 v3.2（Mac / NVIDIA / 云GPU 统一版）
# 用法:   ./video-restore.sh <剧名文件夹或单个视频> [输出目录]
# 环境变量:
#   SR_MODEL   超分模型，默认 upscayl-lite-4x（快、人脸自然）
#              可选 realesrgan-x4plus（细节版，慢约13倍）、realesr-animevideov3-x3 等
#   SR_SCALE   超分倍率，默认按模型名结尾 -x2/-x3/-x4 推断（其余按 4）
#   PRE43_UP   4:3 类片源(宽高比<1.5)是否先 lanczos 放大到 854x640 再超分: 默认 1 = 是
#              (2026-12-11 对比六种流程后选定的流程③, 细节最多、边缘干净, 见 runbook §10.3); 设 0 = 按原尺寸超分(更软)
#   RE_BIN     自定义 realesrgan-ncnn-vulkan 可执行文件路径
#   TOOL_DIR   Mac 上 sr_tool 目录（含二进制和全套模型），默认 ~/gezai_restore/sr_tool
#   TILE/JOBS  手动覆盖自动调优（如 TILE=256 降显存）
#   CRF        输出质量（默认 17；空间紧张可用 20，体积约省 55%）
#   NOISE_S    颗粒强度 alls（默认 3；2 约再省 20-30%，颗粒感略减）
# 三阶段: ffmpeg 清洗(deblock+hqdn3d→放进 854x480; 4:3 类→放大到 854x640) → Real-ESRGAN 超分 → 1920x1080(4:3 类 1440x1080), x264 crf17+颗粒
# 断点续跑: 输出已存在则跳过；.stage1_done 跳过抽帧；frames_out 数量不够才跑超分；换模型/倍率自动重跑超分
#
# v3.2 (2026-12-11): 4:3 类片源默认先放大到 854x640 再超分(流程③); 收尾尺寸写死(16:9 → 1920x1080, 4:3 → 1440x1080), 不靠
#   force_original_aspect_ratio 的取整(ffmpeg 4.4 和 7 的结果不一样); 帧序列按方形像素存(setsar=1)
# v3.1 (2026-12-11) —— 来自 2026-11~12 批量生产 311 集的教训，详见 runbook §10：
#   - 倍率跟模型走（原来写死 -s 4，realesr-animevideov3-x3 这类模型跑不对）
#   - 画幅自适应：清洗阶段等比放进 854x480、合成阶段等比放进 1920x1080
#       16:9 片源结果与 v3 完全相同（854x480 → 1920x1080）；4:3 片源输出 1440x1080，不再被横向拉宽
#   - 片源预检：抽帧前扫原片的零空洞（holes.py）；抽帧后帧数必须 ≈ 时长×帧率；抽帧日志里不能有解码报错。
#       三项任一不过 → 这一集跳过并报告（BAD SOURCE），最后退出码 1
#   - 先写 .part：帧数、零空洞校验通过才改名为成品
#   - 跳过 macOS 的 ._xxx 附属文件
set -uo pipefail
SRC="${1:?Usage: video-restore.sh <folder-or-file> [outdir]}"
SR_MODEL="${SR_MODEL:-upscayl-lite-4x}"
PRE43_UP="${PRE43_UP:-1}"
case "$SR_MODEL" in
  upscayl-lite-4x) SPF=1 ;;      # 秒/帧基准: Apple M1
  realesrgan-x4plus) SPF=13 ;;
  realesr-animevideov3-x2|realesr-animevideov3-x3) SPF=0.5 ;;
  *) SPF=5 ;;
esac
SR_SCALE="${SR_SCALE:-}"
[ -n "$SR_SCALE" ] || { case "$SR_MODEL" in *-x2) SR_SCALE=2 ;; *-x3) SR_SCALE=3 ;; *) SR_SCALE=4 ;; esac; }

R="$(cd "$(dirname "$0")" && pwd)"
TOOL_DIR="${TOOL_DIR:-$HOME/gezai_restore/sr_tool}"
mkdir -p "$R/logs"
ERR_PAT='Invalid NAL unit size|error while decoding|missing picture in access unit|Error splitting the input|corrupt decoded frame'

# 零空洞检查需要 python3 和同目录的 holes.py；缺任一样就只提示、不拦（其余两项预检仍然生效）
have_holes() { command -v python3 >/dev/null 2>&1 && [ -f "$R/holes.py" ]; }
holes_of() { python3 "$R/holes.py" "$1" 2>&1 | head -n 1; }   # 输出 OK 或 HOLES n: ...

# ---------- 输出目录（默认优先移动硬盘，否则家目录） ----------
if [ -n "${2:-}" ]; then OUT_BASE="$2"
elif [ -d /Volumes/Elements ]; then OUT_BASE="/Volumes/Elements/歌仔戏修复"
else OUT_BASE="$HOME/video_restore_out"; fi
mkdir -p "$OUT_BASE/.work"

# ---------- GPU 自动调优 ----------
VRAM_MB=0; GPU_DESC="auto"
if command -v nvidia-smi >/dev/null 2>&1; then
  VRAM_MB=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' ')
  [ -n "$VRAM_MB" ] || VRAM_MB=0
  GPU_DESC="NVIDIA $(nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1) ${VRAM_MB}MB"
fi
if [ -z "${TILE:-}" ]; then
  if [ "$VRAM_MB" -gt 0 ]; then TILE=0; else TILE=448; fi   # NVIDIA: 0=自动不切tile；Mac: 验证过的安全值
fi
if [ -z "${JOBS:-}" ]; then
  if [ "$VRAM_MB" -gt 0 ]; then JOBS="2:2:4"; else JOBS="1:1:2"; fi
fi
if [ "$VRAM_MB" -gt 0 ]; then SPF=$(awk "BEGIN{print $SPF*0.08}"); fi   # NVIDIA 约快 12 倍

# ---------- Linux: Vulkan 运行库检查 ----------
if [ "$(uname)" = "Linux" ] && ! ldconfig -p 2>/dev/null | grep -q libvulkan; then
  echo "NOTE: 缺 libvulkan，尝试自动安装（需要 root/sudo）..."
  (apt-get install -y libvulkan1 2>/dev/null || sudo apt-get install -y libvulkan1 2>/dev/null) \
    || echo "  请手动安装: apt install libvulkan1（NVIDIA 驱动自带 Vulkan ICD）"
fi

# ---------- 找 realesrgan-ncnn-vulkan 二进制 ----------
find_bin() {
  [ -n "${RE_BIN:-}" ] && { [ -x "$RE_BIN" ] && return 0; return 1; }
  local c
  for c in "$TOOL_DIR/realesrgan-ncnn-vulkan" "$R/realesrgan-ncnn-vulkan" "$(command -v realesrgan-ncnn-vulkan 2>/dev/null)"; do
    [ -n "$c" ] && [ -x "$c" ] && RE_BIN="$c" && return 0
  done
  return 1
}
if ! find_bin; then
  # Linux 无二进制时自动下载官方 ubuntu 构建（Mac 请手动放置，见 runbook）
  if [ "$(uname)" = "Linux" ] && command -v curl >/dev/null 2>&1; then
    url=$(curl -sL https://api.github.com/repos/xinntao/Real-ESRGAN/releases/latest \
          | grep -oE 'https://[^"]+ubuntu[^"]*\.zip' | head -1)
    if [ -n "$url" ]; then
      echo "NOTE: 未找到二进制，自动下载 $url"
      d="$R/.sr_dl"; rm -rf "$d"; mkdir -p "$d"
      if curl -sL "$url" -o "$d/pkg.zip" && unzip -q -o "$d/pkg.zip" -d "$d"; then
        b=$(find "$d" -type f -name realesrgan-ncnn-vulkan | head -1)
        if [ -n "$b" ]; then chmod +x "$b"; RE_BIN="$b"; echo "  ok: $RE_BIN"; fi
      fi
    fi
  fi
fi
if [ -z "${RE_BIN:-}" ] || [ ! -x "$RE_BIN" ]; then
  echo "ERROR: 找不到 realesrgan-ncnn-vulkan。放到 \$TOOL_DIR 或 \$PATH，或 RE_BIN= 指定路径（runbook 有安装说明）"
  exit 1
fi

# ---------- 找模型目录（须含所选模型的 .param） ----------
MODELS_DIR=""
for c in "${RE_BIN%/*}/models" "$TOOL_DIR/models" "$R/models"; do
  if [ -f "$c/$SR_MODEL.param" ]; then MODELS_DIR="$c"; break; fi
done
if [ -z "$MODELS_DIR" ]; then
  echo "ERROR: 找不到模型 $SR_MODEL（找过 ${RE_BIN%/*}/models、\$TOOL_DIR/models、\$R/models）"
  exit 1
fi

have_holes && HOLES_NOTE="zero-hole scan on" || HOLES_NOTE="zero-hole scan OFF (needs python3 + holes.py next to the script)"
echo "=== gpu=$GPU_DESC | model=$SR_MODEL x$SR_SCALE ($MODELS_DIR) | tile=$TILE jobs=$JOBS | bin=$RE_BIN | $HOLES_NOTE ==="

# ---------- 收集输入 ----------
shopt -s nullglob
if [ -f "$SRC" ]; then
  SERIES=$(basename "$(dirname "$SRC")"); FILES=("$SRC")
else
  SERIES=$(basename "$SRC"); FILES=("$SRC"/*.mp4 "$SRC"/*.mkv "$SRC"/*.mov "$SRC"/*.webm "$SRC"/*.avi)
fi
[ ${#FILES[@]} -eq 0 ] && { echo "ERROR: no video files in $SRC"; exit 1; }

OUTDIR="$OUT_BASE/${SERIES}_fixed"; mkdir -p "$OUTDIR"
BAD=""   # 片源预检没过的集，最后汇总
IDX=0
for f in "${FILES[@]}"; do
  base=$(basename "$f"); base="${base%.*}"
  case "$(basename "$f")" in ._*) continue ;; esac            # macOS 附属文件，不是视频
  IDX=$((IDX+1)); out="$OUTDIR/${base}.mp4"
  echo "[$IDX/${#FILES[@]}] $base"
  [ -f "$out" ] && { echo "  SKIP (exists)"; continue; }
  W="$OUT_BASE/.work/${SERIES}__${base}"; mkdir -p "$W/frames_in" "$W/frames_out"
  xl="$R/logs/${SERIES}__${base}.extract.log"
  bad_source() { echo "  BAD SOURCE: $* → skipped"; rm -rf "$W"; BAD="$BAD
  $base: $*"; }
  # 时长和帧率各查一次（ffprobe 的 default 输出按流自身的字段顺序打印，不能靠行号取）
  dur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of default=nw=1:nk=1 "$f" 2>/dev/null)
  case "$dur" in ''|N/A) dur=$(ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$f" 2>/dev/null) ;; esac
  fps_in=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of default=nw=1:nk=1 "$f" 2>/dev/null)
  case "$fps_in" in ''|0/0|N/A) fps_in=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of default=nw=1:nk=1 "$f" 2>/dev/null) ;; esac
  expect=$(awk -v d="$dur" -v f="$fps_in" 'BEGIN{split(f,a,"/"); if (a[2]=="" || a[2]==0 || d=="" || d+0<=0) {print 0; exit}; printf "%d", d*a[1]/a[2]+0.5}')
  width=$(ffprobe -v error -select_streams v:0 -show_entries stream=width -of default=nw=1:nk=1 "$f" 2>/dev/null)
  height=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of default=nw=1:nk=1 "$f" 2>/dev/null)

  # 片源预检①: 原片里的零空洞（文件没写完整）
  if have_holes; then
    h=$(holes_of "$f")
    case "$h" in OK) ;; *) bad_source "zero-hole scan: $h"; continue ;; esac
  fi

  # 阶段1: 清洗 + 放进 854x480 框
  # 4:3 类片源先放大到 854x640 再超分(流程③, 默认); 其余等比放进 854x480。PRE 同时决定收尾宽度 OUT_W
  PRE="854:480:force_original_aspect_ratio=decrease:force_divisible_by=2"; OUT_W=1920
  if [ -n "$width" ] && [ -n "$height" ] && [ "$height" -gt 0 ] && [ $(( width * 1000 / height )) -lt 1500 ]; then
    OUT_W=1440                              # 4:3 类片源: 收尾 1440x1080
    [ "$PRE43_UP" = "1" ] && PRE="854:640"  # 默认先放大到 854x640 再超分(流程③)
  fi
  if [ ! -f "$W/.stage1_done" ]; then
    ffmpeg -hide_banner -y -i "$f" \
      -vf "deblock=filter=weak,hqdn3d=1.5:1.5:4:4,scale=${PRE}:flags=lanczos,setsar=1" \
      -start_number 0 "$W/frames_in/%06d.png" >"$xl" 2>&1 || { bad_source "ffmpeg could not extract (see $xl)"; continue; }
    touch "$W/.stage1_done"
  fi
  n_in=$(ls "$W/frames_in" | wc -l | tr -d ' ')
  # 片源预检②③: 帧数 ≈ 时长×帧率；抽帧时没有解码报错
  if [ "$expect" -gt 0 ]; then
    tol=$(( expect / 200 + 5 ))
    if [ "$n_in" -gt $((expect + tol)) ] || [ "$n_in" -lt $((expect - tol)) ]; then
      bad_source "extracted $n_in frames, the source should have $expect (${dur}s x $fps_in)"
      continue
    fi
  fi
  if [ -s "$xl" ]; then
    errs=$(grep -c -E "$ERR_PAT" "$xl")
    if [ "$errs" -gt 0 ]; then bad_source "$errs decoder error line(s) while extracting (see $xl)"; continue; fi
  fi
  echo "  frames: $n_in, ETA ~$(awk "BEGIN{printf \"%.1f\", $n_in*$SPF/3600}")h"

  # 阶段2: Real-ESRGAN（换模型或倍率自动重跑，绝不混用不同模型的输出）
  if [ -f "$W/.model" ] && [ "$(cat "$W/.model")" != "$SR_MODEL x$SR_SCALE $PRE" ]; then
    echo "  NOTE: switching model, redo SR stage"; rm -f "$W"/frames_out/*
  fi
  n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l | tr -d ' ')
  if [ "$n_out" -lt "$n_in" ]; then
    "$RE_BIN" -i "$W/frames_in" -o "$W/frames_out" -m "$MODELS_DIR" \
       -n "$SR_MODEL" -s "$SR_SCALE" -t "$TILE" -f jpg -j "$JOBS" >> "$R/logs/${SERIES}__${base}.log" 2>&1 \
      || { echo "  FAIL sr, see logs"; exit 1; }
    echo "$SR_MODEL x$SR_SCALE $PRE" > "$W/.model"
  fi
  n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l | tr -d ' ')

  # 阶段3: 收到 1080p(16:9 → 1920x1080; 4:3 预放大过的 → 1440x1080) + 轻颗粒 + 原音轨；先写 .part，校验通过才改名
  fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f")
  ac=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$f")
  if [ "$ac" = "aac" ]; then A="-c:a copy"; else A="-c:a aac -b:a 160k"; fi
  part="$out.part"
  ffmpeg -hide_banner -y -framerate "$fps" -i "$W/frames_out/%06d.jpg" -i "$f" \
    -vf "scale=${OUT_W}:1080:flags=lanczos,noise=alls=${NOISE_S:-3}:allf=t" \
    -map 0:v -map "1:a?" -c:v libx264 -crf ${CRF:-17} -preset medium -pix_fmt yuv420p $A -f mp4 "$part" \
    || { echo "  FAIL mux"; rm -f "$part"; exit 1; }
  sync
  enc_n=$(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 "$part" 2>/dev/null)
  if [ -n "$enc_n" ] && [ "$enc_n" -lt $((n_out - 3)) ]; then
    echo "  FAIL: the file has $enc_n frames, expected $n_out (kept .work for a retry)"; rm -f "$part"; exit 1
  fi
  if have_holes; then
    h=$(holes_of "$part")
    if [ "$h" != "OK" ]; then echo "  FAIL: the output has zero holes ($h); storage problem? (kept .work)"; rm -f "$part"; exit 1; fi
  fi
  mv -f "$part" "$out"
  rm -rf "$W"
  echo "  DONE -> $out ($(ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 "$out" | tr ',' 'x'))"
done
echo "=== ALL DONE: $OUTDIR ==="
if [ -n "$BAD" ]; then
  echo "=== BAD SOURCES (nothing written for them):$BAD ==="
  exit 1
fi
