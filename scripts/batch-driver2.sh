#!/bin/bash
# batch-driver2.sh v3.7 — 双车道流水线(抽帧 → 超分 → 编码 → 拷盘并校验)
#
# v3.7 (2026-12-11): 4:3 类片源(宽高比 < 1.5)抽帧时先 lanczos 放大到 854x640 再超分(流程③), 输出 1440x1080。
#   2026-12-11 用陈三五娘第 1 集对比了六种流程: 原尺寸 X3 干净但偏软; 854x640 预放大细节明显多、边缘干净;
#   960x720 预放大最锐但有淡白边; upscayl-lite-4x 有油画感; 不去噪则噪点都在。用户选了这一种。
#   16:9 片源完全不受影响(仍是 854x480 → x3 → 1920x1080)。日志里会写一行 PRESCALE。
# v3.6 (2026-12-10, 为第二批而改):
#   - 片源根目录可以有多个(SRC_BASES): /mnt/e/杨丽花 /mnt/e/叶青; 跳过 ._ 开头的文件(macOS 的附属文件)
#   - 画幅自适应: 等比缩进 854x480 再 x3 → 16:9 片源和以前完全一样(854x480 → 1920x1080);
#     4:3 片源(叶青 陈三五娘 640x480)→ 640x480 → 1920x1440 → 输出 1440x1080, 保持 4:3 不变形
#   - 片源预检(2026-12-07 发现 4 集成品带硬伤, 原因是原片里有没写进去的零空洞):
#       抽帧前 holes.py 扫原片, 有零空洞 → SRC_HOLE 跳过;
#       抽帧后帧数必须 ≈ 原片时长×帧率(FRAMES_BAD 跳过), 抽帧日志里解码报错 >0 行 → DECODE_ERR 跳过
#       (旧日志 297 个里只有那 4 集有解码报错, 其余 293 个都是 0 行);
#       被跳过的集记在 /root/.bad_sources, 工作目录留 .bad 标记
#   - 拷盘校验: 成品拷到移动硬盘后用 cmp 逐字节比对, 一致才删本地副本(之前有 2 个成品拷盘后尾部是零)
#   - 成品自身也过一遍零空洞检查
#   - 开跑前等移动硬盘(最长 24 小时); /root/.only 存在时只处理匹配的集(试跑用);
#     bash batch-driver2.sh --list 只列出待处理的清单就退出
# v3 (2026-11-03): exec </dev/null 防子进程吞清单 stdin; gpu_lane 用 fd3 读清单; 等待上限 10h; RE 退出后自动缺帧补修
# v3.5 (2026-11-05): WORK 在 D 盘原生 NTFS(免 UNC 写入塌方), SR_MODEL=realesr-animevideov3-x3
exec </dev/null
# 路径都可以用环境变量覆盖(本地用假超分器做端到端测试时用): SRC_BASES OUT_USB OUT_LOCAL WORK LOG SRLOG BAD ONLY RE HOLES
SRC_BASES=${SRC_BASES:-"/mnt/e/杨丽花 /mnt/e/叶青"}
OUT_USB=${OUT_USB:-/mnt/e/歌仔戏修复}
OUT_LOCAL=${OUT_LOCAL:-/root/out}
WORK=${WORK:-/mnt/d/wsl/work}
LOG=${LOG:-/root/batch.log}
SRLOG=${SRLOG:-/root/srlogs}
BAD=${BAD:-/root/.bad_sources}
ONLY=${ONLY:-/root/.only}
RE=${RE:-/usr/local/bin/realesrgan-ncnn-vulkan}
HOLES=${HOLES:-/root/holes.py}
LIST=${LIST:-/root/.episodelist}
STOPF=${STOPF:-/root/.STOP_BATCH}
CRF=20; NOISE=2
MODELS=/mnt/d/wsl/models
SR_MODEL=realesr-animevideov3-x3
SR_SCALE=3
VRAM_MIN=1200   # MiB that must be free before RE starts (measured 2026-12-10: RE itself needs a few hundred)
ERR_PAT='Invalid NAL unit size|error while decoding|missing picture in access unit|Error splitting the input|corrupt decoded frame'

mkdir -p "$OUT_LOCAL" "$SRLOG"; find "$WORK" -name .sr_fail -delete 2>/dev/null
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
disk_ok() { [ -d "$OUT_USB" ]; }
wait_mount() { local i=0; while [ $i -lt 1440 ]; do disk_ok && return 0; sleep 60; i=$((i+1)); done; return 1; }
mark_bad() { # series base reason...
  local series=$1 base=$2; shift 2
  rm -rf "$WORK/${series}__${base}/frames_in" "$WORK/${series}__${base}/frames_out"
  mkdir -p "$WORK/${series}__${base}"; touch "$WORK/${series}__${base}/.bad"
  grep -q -F -x "$series|$base" "$BAD" 2>/dev/null || echo "$series|$base" >> "$BAD"
  log "$*"
}

# ---- 等移动硬盘, 生成处理清单(硬盘已有成品的剔除) ----
wait_mount || { log "ABORT 移动硬盘 24 小时内没有出现"; exit 1; }
touch "$BAD"
: > "$LIST" || { log "ABORT 写不了清单 $LIST"; exit 1; }
for base in $SRC_BASES; do
  [ -d "$base" ] || continue
  for d in "$base"/*/; do
    s=$(basename "$d"); src="$base/$s"; [ -d "$src" ] || continue
    for f in "$src"/*.mp4 "$src"/*.mkv "$src"/*.mov "$src"/*.avi; do
      [ -f "$f" ] || continue
      b=$(basename "$f"); b="${b%.*}"
      case "$b" in ._*) continue ;; esac                                  # macOS 附属文件
      [ -f "$OUT_USB/${s}_fixed/${b}.mp4" ] && continue                   # 已有成品
      grep -q -F -x "$s|$b" "$BAD" && continue                            # 片源预检没过的
      echo "$s|$f|$b" >> "$LIST"
    done
  done
done
if [ -s "$ONLY" ]; then
  grep -F -f "$ONLY" "$LIST" > "$LIST.only" && mv -f "$LIST.only" "$LIST"
  log "ONLY: $ONLY 存在 → 本轮只处理匹配的集"
fi
if [ "${1:-}" = "--list" ]; then cat "$LIST"; exit 0; fi
TOTAL=$(wc -l < "$LIST" 2>/dev/null | tr -dc '0-9')
case "$TOTAL" in ''|*[!0-9]*) log "ABORT 清单 $LIST 读不了"; exit 1 ;; esac
log "PIPE_START v3.7 crf=$CRF noise=$NOISE model=$SR_MODEL 待修=$TOTAL 集"
[ "$TOTAL" -eq 0 ] && { log "PIPE_ALL_DONE"; exit 0; }
log "清单: $(cut -d'|' -f1,3 "$LIST" | tr '\n' ';' | cut -c1-2000)"

# ---- GPU 车道 ----
wait_vram() { # 显存被桌面程序占着时等一会再开 RE
  local i=0 free
  while [ $i -lt 36 ]; do
    free=$(nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null | head -n 1 | tr -dc '0-9')
    [ -z "$free" ] && return 0
    [ "$free" -ge "$VRAM_MIN" ] && return 0
    [ $i -eq 0 ] && log "GPU_VRAM_LOW free=${free}MiB < ${VRAM_MIN}MiB → 每 5 分钟再看, 最多等 3 小时"
    sleep 300; i=$((i+1))
  done
}
gpu_lane() {
  while IFS='|' read -r -u 3 series f base; do
    W="$WORK/${series}__${base}"
    [ -f "$OUT_USB/${series}_fixed/${base}.mp4" ] && continue
    [ -f "$W/.bad" ] && continue
    [ -f "$W/.sr_done" ] && continue
    n=0; while [ ! -f "$W/.stage1_done" ] && [ ! -f "$W/.bad" ] && [ $n -lt 1200 ]; do sleep 30; n=$((n+1)); done
    [ -f "$W/.bad" ] && continue
    [ -f "$W/.stage1_done" ] || { log "GPU_SKIP $series/$base (10h无抽帧)"; continue; }
    n_in=$(ls "$W/frames_in" | wc -l)
    n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l)
    rc=0
    if [ "$n_out" -lt "$n_in" ]; then
      if [ "$n_out" -gt 0 ]; then
        # 断点续修: 已有部分成果(上次中断), 只补缺帧, 不全量重跑
        log "SR_RESUME $series/$base (已有 $n_out/$n_in, 只补缺帧)"
      else
        log "SR_START $series/$base ($n_in 帧)"
        wait_vram
        "$RE" -i "$W/frames_in" -o "$W/frames_out" -m "$MODELS" -n "$SR_MODEL" \
          -s "$SR_SCALE" -t 0 -f jpg -j 2:2:4 </dev/null >> "$SRLOG/${series}__${base}.sr.log" 2>&1
        rc=$?
        n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l)
      fi
      if [ "$n_out" -lt "$n_in" ]; then
        comm -23 <(ls "$W/frames_in" | sed 's/\.png$//' | sort) \
                 <(ls "$W/frames_out" 2>/dev/null | sed 's/\.jpg$//' | sort) > "$W/.missing"
        mcount=$(grep -c . "$W/.missing" 2>/dev/null || echo 99999)
        if [ "$mcount" -gt 0 ] && [ "$mcount" -le 200000 ]; then
          log "SR_GAP $series/$base 缺 $mcount 帧, 补修"
          T="$W/.gapfix"; rm -rf "$T"; mkdir -p "$T/in" "$T/out"
          while read -r s; do cp "$W/frames_in/$s.png" "$T/in/"; done < "$W/.missing"
          wait_vram
          "$RE" -i "$T/in" -o "$T/out" -m "$MODELS" -n "$SR_MODEL" \
            -s "$SR_SCALE" -t 0 -f jpg -j 2:2:4 </dev/null >> "$SRLOG/${series}__${base}.sr.log" 2>&1
          for jf in "$T/out"/*.jpg; do [ -f "$jf" ] && mv -f "$jf" "$W/frames_out/"; done
          rm -rf "$T"
          n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l)
        fi
        # 邻帧复制兜底: RE 也产不出的帧, 复制前一帧顶上(1帧=33ms, 视觉不可辨)
        if [ "$n_out" -lt "$n_in" ]; then
          comm -23 <(ls "$W/frames_in" | sed 's/\.png$//' | sort) \
                   <(ls "$W/frames_out" 2>/dev/null | sed 's/\.jpg$//' | sort) > "$W/.missing"
          filled=0
          while read -r s; do
            prev=$(printf '%06d' $((10#$s - 1)))
            if [ -f "$W/frames_out/$prev.jpg" ]; then cp -f "$W/frames_out/$prev.jpg" "$W/frames_out/$s.jpg"; filled=$((filled+1)); fi
          done < "$W/.missing"
          rm -f "$W/.missing"
          [ "$filled" -gt 0 ] && log "SR_GAP_FILLED $series/$base 邻帧复制 $filled 帧"
          n_out=$(ls "$W/frames_out" 2>/dev/null | wc -l)
        fi
      fi
      if [ "$n_out" -lt "$n_in" ]; then log "SR_FAIL $series/$base (rc=$rc $n_out/$n_in)"; touch "$W/.sr_fail"; continue; fi
    fi
    touch "$W/.sr_done"; log "SR_DONE $series/$base"
  done 3< "$LIST"
  log "GPU_LANE_FINISHED"
}

# ---- CPU 车道(预抽帧 + 编码 + 落盘) ----
extract_ep() { # series file base
  local series=$1 f=$2 base=$3 W="$WORK/${1}__${3}"
  [ -f "$OUT_USB/${series}_fixed/${base}.mp4" ] && return 0
  [ -f "$W/.stage1_done" ] && return 0
  [ -f "$W/.bad" ] && return 1
  mkdir -p "$W/frames_in" "$W/frames_out"
  local xl="$SRLOG/${series}__${base}.extract.log"
  log "EXTRACT $series/$base"
  # 预检①: 原片里的零空洞
  local h; h=$(python3 "$HOLES" "$f" 2>/dev/null | head -n 1)
  case "$h" in OK) ;; *) mark_bad "$series" "$base" "SRC_HOLE $series/$base (${h:-扫描失败}) → 不做, 等换片源"; return 1 ;; esac
  # 基准: 视频轨时长 × 帧率 = 应抽到的帧数
  local dur fps expect
  dur=$(ffprobe -v error -select_streams v:0 -show_entries stream=duration -of csv=p=0 "$f")
  case "$dur" in ''|N/A) dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$f") ;; esac
  fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of csv=p=0 "$f")
  case "$fps" in ''|0/0|N/A) fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f") ;; esac
  expect=$(python3 -c 'import sys
d=float(sys.argv[1]); n,_,x=sys.argv[2].partition("/")
print(int(round(d*float(n)/float(x))) if x not in ("","0") else "")' "$dur" "$fps" 2>/dev/null)
  # 画幅自适应 + 4:3 的预放大(流程③, 2026-12-11 用户看过对比后选定):
  #   16:9        → 等比放进 854x480(与 311 集那批完全相同: 854x480 → x3 → 1920x1080)
  #   宽高比 <1.5 → 先 lanczos 放大到 854x640 再 x3 → 1440x1080。对比里细节最多、边缘干净(基本无光晕);
  #                 超分从 0.039 变 0.064 秒/帧, 但仍短于每集抽帧 28 分钟 + 编码 64 分钟, 整集耗时不变
  #   其他比例    → 等比放进 854x480
  #   setsar=1: 帧序列一律按方形像素存
  #   收尾尺寸在 finish_ep 里写死(16:9 → 1920x1080, 预放大过的 4:3 → 1440x1080); 工作目录里的 .pre43 记住这一集是哪一种
  local w h scl
  w=$(ffprobe -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$f" 2>/dev/null | tr -dc '0-9')
  h=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$f" 2>/dev/null | tr -dc '0-9')
  if [ -n "$w" ] && [ -n "$h" ] && [ "$h" -gt 0 ] && [ $(( w * 1000 / h )) -lt 1500 ]; then
    scl="854:640"; touch "$W/.pre43"
    log "PRESCALE $series/$base: ${w}x${h} 是 4:3 类片源 → 先放大到 854x640 再超分(流程③)"
  else
    scl="854:480:force_original_aspect_ratio=decrease:force_divisible_by=2"; rm -f "$W/.pre43"
  fi
  : > "$xl"
  ffmpeg -hide_banner -y -i "$f" </dev/null \
    -vf "deblock=filter=weak,hqdn3d=1.5:1.5:4:4,scale=${scl}:flags=lanczos,setsar=1" \
    -start_number 0 "$W/frames_in/%06d.png" >> "$xl" 2>&1
  local rc=$? n errs tol
  n=$(ls "$W/frames_in" | wc -l)
  errs=$(grep -c -E "$ERR_PAT" "$xl")
  if [ -n "$expect" ]; then
    tol=$(( expect / 200 + 5 ))
    if [ $rc -ne 0 ] || [ "$n" -gt $((expect + tol)) ] || [ "$n" -lt $((expect - tol)) ]; then
      mark_bad "$series" "$base" "FRAMES_BAD $series/$base: 抽到 $n 帧, 原片应有 $expect (ffmpeg rc=$rc) → 不做, 等换片源"
      return 1
    fi
  else
    [ $rc -ne 0 ] && { mark_bad "$series" "$base" "EXTRACT_FAIL $series/$base (rc=$rc, 无法算应抽帧数)"; return 1; }
    log "FRAMES_UNKNOWN $series/$base: 算不出应抽帧数($dur s × $fps), 只查解码报错"
  fi
  if [ "$errs" -gt 0 ]; then
    mark_bad "$series" "$base" "DECODE_ERR $series/$base: 抽帧时解码报错 $errs 行(片源有损坏) → 不做, 等换片源"
    return 1
  fi
  touch "$W/.stage1_done"
}
finish_ep() { # series file base : 等SR → 编码 → 查成品 → 拷盘(校验) → 删工作目录
  local series=$1 f=$2 base=$3
  local W="$WORK/${series}__${base}" OUTDIR="$OUT_LOCAL/${series}_fixed"
  local usb_dir="$OUT_USB/${series}_fixed" usb_f="$OUT_USB/${series}_fixed/${base}.mp4"
  [ -f "$usb_f" ] && { log "SKIP $series/$base"; return 0; }
  [ -f "$W/.bad" ] && return 0
  mkdir -p "$OUTDIR" "$usb_dir"
  local out="$OUTDIR/${base}.mp4" part="$OUTDIR/${base}.mp4.part"
  if [ ! -f "$out" ]; then
    [ -f "$W/.stage1_done" ] || { log "ENCODE_SKIP $series/$base (无抽帧)"; return 0; }
    n=0; while [ ! -f "$W/.sr_done" ] && [ ! -f "$W/.sr_fail" ] && [ $n -lt 1200 ]; do sleep 30; n=$((n+1)); done
    if [ -f "$W/.sr_fail" ] || [ ! -f "$W/.sr_done" ]; then log "ENCODE_SKIP $series/$base (SR未完成)"; return 0; fi
    local fps ac A el="$SRLOG/${series}__${base}.encode.log"
    fps=$(ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 "$f")
    ac=$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$f")
    if [ "$ac" = "aac" ]; then A="-c:a copy"; else A="-c:a aac -b:a 160k"; fi
    log "ENCODE $series/$base crf=$CRF"
    : > "$el"
    # 收尾尺寸写死, 不靠 force_original_aspect_ratio 的取整(ffmpeg 4.4 和 7 的结果不一样):
    #   16:9 → scale=1920:1080(与以前那 311 集的编码参数完全相同);  4:3 预放大过的 → scale=1440:1080(2562x1920 → 1440x1080, 正好 4:3)
    local outw=1920
    [ -f "$W/.pre43" ] && outw=1440
    ffmpeg -hide_banner -y -framerate "$fps" -i "$W/frames_out/%06d.jpg" -i "$f" </dev/null \
      -vf "scale=${outw}:1080:flags=lanczos,noise=alls=${NOISE}:allf=t" \
      -map 0:v -map "1:a?" -c:v libx264 -crf "$CRF" -preset medium -pix_fmt yuv420p $A -f mp4 "$part" >> "$el" 2>&1 \
      || { log "ENCODE_FAIL $series/$base"; rm -f "$part"; return 0; }
    # 帧数守卫: 编码输出帧数必须≈frames_out 数, 防静默截断成短视频后误删工作目录
    local nfo enc_n
    nfo=$(ls "$W/frames_out" | wc -l)
    enc_n=$(ffprobe -v error -select_streams v:0 -show_entries stream=nb_frames -of csv=p=0 "$part" 2>/dev/null)
    enc_n=${enc_n:-0}
    if [ "$enc_n" -lt $((nfo - 3)) ]; then
      log "ENCODE_SHORT $series/$base (编码$enc_n/应有$nfo帧, 保留工作目录待查)"
      rm -f "$part"; return 0
    fi
    # 成品自身不能有零空洞
    local h; h=$(python3 "$HOLES" "$part" 2>/dev/null | head -n 1)
    case "$h" in OK) ;; *) log "OUT_HOLE $series/$base ($h) → 停止流水线, 需要人来看"; touch "$STOPF"; kill "$GPU_PID" 2>/dev/null; kill $$ 2>/dev/null ;; esac
    mv -f "$part" "$out"
  fi
  wait_mount || { log "ABORT 移动硬盘不可达"; kill $$ 2>/dev/null; return 1; }
  if cp -f "$out" "$usb_dir/${base}.mp4.part" && mv -f "$usb_dir/${base}.mp4.part" "$usb_f"; then
    # 拷盘校验: 逐字节比对, 一致才删本地副本
    if cmp -s "$out" "$usb_f"; then
      rm -f "$out"; rm -rf "$W"
      log "DONE $series/$base -> $(du -h "$usb_f" | cut -f1) crf=$CRF"
    else
      rm -f "$usb_f"
      log "COPY_VERIFY_FAIL $series/$base: 硬盘上的副本与本地不一致 → 已删, 下一轮重拷"
    fi
  else
    rm -f "$usb_dir/${base}.mp4.part"; log "WARN $series/$base 拷贝失败, 成品暂留本地"
  fi
}

gpu_lane & GPU_PID=$!
mapfile -t EPS < "$LIST"; N=${#EPS[@]}
IFS='|' read -r s0 f0 b0 <<< "${EPS[0]}"; extract_ep "$s0" "$f0" "$b0"
i=0
while [ $i -lt $N ]; do
  IFS='|' read -r s f b <<< "${EPS[$i]}"
  j=$((i+1))
  if [ $j -lt $N ]; then IFS='|' read -r s2 f2 b2 <<< "${EPS[$j]}"; extract_ep "$s2" "$f2" "$b2"; fi
  finish_ep "$s" "$f" "$b"
  i=$((i+1))
done
wait $GPU_PID 2>/dev/null
log "PIPE_ALL_DONE"
