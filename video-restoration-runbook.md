# 老视频 AI 修复 Runbook（Real-ESRGAN 三阶段流水线）

> **用途**：把老电视录像画质（歌仔戏、老剧、老动画）修复成 1080P 高清。一条命令批量整部剧，断点续跑。
> **前提**：`ffmpeg`/`ffprobe` 已装；`realesrgan-ncnn-vulkan` 二进制 + 模型（脚本会自动找，Linux 缺失时自动下载官方包）。
> **目标**：`./video-restore.sh 某剧文件夹` → 输出 `某剧_fixed/*.mp4`（x264 + 原音轨；16:9 片源 1920×1080，4:3 片源 1440×1080 不变形）。

- 脚本：[scripts/video-restore.sh](scripts/video-restore.sh)（Mac / NVIDIA / 云GPU 统一，自动调优）
- 模型：[scripts/models/](scripts/models/) 已内置默认模型 `upscayl-lite-4x`（其余模型见 §6）
- 无人值守批量版：[scripts/batch-driver2.sh](scripts/batch-driver2.sh)（双车道 + 守护进程，2026-11~12 用它跑了 311 集，见 §10.5）
- 片源体检：[scripts/holes.py](scripts/holes.py)（找文件里没写进去的零空洞，见 §10.1）
- 换流程/换模型前先看效果：[scripts/ab-compare.sh](scripts/ab-compare.sh)（几种流程各出一份静帧和样片，见 §10.3）
- 改完脚本的回归测试：[scripts/restore-test.sh](scripts/restore-test.sh)（用假的超分器端到端跑一遍，不需要 GPU）

> **2026-12 重要更新（§10）**：① 片源预检——原片不完整时流水线以前照样出成品，结果是 4 集带硬伤；② 画幅自适应——4:3 片源不再被拉宽；③ 成品写盘后校验；④ 4:3 片源的超分流程做过对比，推荐"先放大再超分"。

---

## 1. 一句话跑起来

```bash
git clone git@github.com:gengshenchen/aimds.git && cd aimds

# Mac（自动用保守 tile，验证过的参数）
./scripts/video-restore.sh /path/to/剧名文件夹 [输出目录]

# NVIDIA 台式机 / 云GPU（自动检测 nvidia-smi，整帧不切 tile，多线程）
./scripts/video-restore.sh /path/to/剧名文件夹 [输出目录]
```

- 不给输出目录时：默认 `/Volumes/Elements/歌仔戏修复/`（不存在则 `~/video_restore_out/`）
- 单文件也行：`./scripts/video-restore.sh /path/to/第01集.mp4`
- 换细节版模型：`SR_MODEL=realesrgan-x4plus ./scripts/video-restore.sh ...`（慢约 13 倍，对已跑集数自动重跑超分阶段，不混用）
- 成品体积旋钮：`CRF=20 NOISE_S=2 ./scripts/video-restore.sh ...`（默认 `17`/`3` 存档级；`20`/`2` 约省 60~70% 体积，正常观看基本无差别，见 §8 FAQ）
- **2026-11 起批量生产实际用的参数**（311 集）：`SR_MODEL=realesr-animevideov3-x3 CRF=20 NOISE_S=2`。倍率不用管，脚本按模型名结尾 `-x3` 自动选。
- **4:3 片源**：默认先放大到 854×640 再超分（§10.3 对比后选定的流程③），输出 1440×1080。想按原尺寸超分（更软）设 `PRE43_UP=0`。

## 2. 三阶段流水线（为什么这么设计）

```mermaid
flowchart LR
    A[原片 mp4<br/>假1080p] -->|deblock + hqdn3d 降噪<br/>lanczos 降到 854x480| B[真实信息量的帧序列]
    B -->|Real-ESRGAN x4<br/>upscayl-lite-4x| C[3416x1920 超分帧]
    C -->|lanczos 收到 1920x1080<br/>轻颗粒 noise=alls=3| D[成品 mp4<br/>x264 crf17 + 原音轨]
```

| 阶段 | 工具/参数 | 为什么 |
|---|---|---|
| ⓪ 体检 | `holes.py` 扫零空洞 → 抽帧后核对帧数、查解码报错 | 原片没下载完整时，超分会"照常"出一片坏成品（§10.1）。v3.1 起不过关的集直接跳过并报告 |
| ① 清洗 | `deblock=filter=weak,hqdn3d=1.5:1.5:4:4` + 等比放进 `854×480` | YouTube 的"1080p"多为 480p 拉大的**假高清**。先降到真实信息量、去块去噪，超分才不会把压缩瑕疵一起放大。等比放进而不是硬拉：16:9 仍是 854×480，4:3 片源是 640×480 |
| ② 超分 | `realesrgan-ncnn-vulkan -n upscayl-lite-4x -s 4` | 轻量模型人脸自然（选型时对比过：`realesrgan-x4plus` 细节锐但慢13倍；Topaz Video AI 会把眼睛修变形，弃用）。批量生产用的是 `realesr-animevideov3-x3 -s 3`（真人歌仔戏上和 X4 同档，更保守少幻觉，快很多） |
| ③ 合成 | `scale=1920:1080`（等比）lanczos + `noise=alls=3:allf=t` 颗粒 + `libx264 crf17 medium` | 超分后轻微收锐 + 一点点动态颗粒，避免"AI 塑料感"；crf17 近乎无损画质；音频 aac 直拷 |

**模型选型速查**（`-n` 参数 / `SR_MODEL` 环境变量）：

| 模型 | 速度(M1基准) | 特点 |
|---|---|---|
| `upscayl-lite-4x` ✅默认 | ~1 秒/帧 | 快、人脸自然、整体观感最好 |
| `realesrgan-x4plus` | ~13 秒/帧 | 细节更锐（毛发/纹理），慢；眼睛偶有瑕疵 |
| `realesr-animevideov3-x4` | ~0.5 秒/帧 | 动画专用，真人视频不适用 |

## 3. 速度基准（一个 24 分钟 ≈ 43000 帧）

| 硬件 | 秒/帧 | 单集耗时 | 备注 |
|---|---|---|---|
| Apple M1 | ~1.0 | ~12h | 功耗低可 24h 挂机 |
| RTX 3060 12G | ~0.2 | ~2.5h | 二手 ~¥1300 |
| RTX 3090 24G | ~0.08 | ~1h | 云租 ~¥1.5-2/时 |
| RTX 4090 24G | ~0.05 | ~35min | 云租 ~¥1.9/时 |
| RTX 4070 Laptop 8G（X3 模型，批量版实测） | 0.04~0.08（看输入大小） | **~94 min** | 超分不是瓶颈：每集抽帧约 28 分钟、编码约 64 分钟（297 集的中位数，§10.6） |

## 4. 断点续跑与批量挂机

脚本自身的续跑机制（**中断后重跑同一条命令即可接着干**）：

| 标记 | 作用 |
|---|---|
| 成品 `xxx.mp4` 已存在 | 整集跳过 `SKIP` |
| `.work/剧__集/.stage1_done` | 阶段①抽帧已完成，跳过 |
| `.work/剧__集/frames_out/` 帧数 == 输入帧数 | 阶段②超分已完成，跳过 |
| `.work/剧__集/.model` ≠ 当前模型 | 自动重跑超分（不混用不同模型输出） |
| 集成功后 | `.work` 工作区自动删除 |
| 成品只写完一半 | 先写 `xxx.mp4.part`，帧数和零空洞校验通过才改名；中途断电/被杀不会留下半截成品被当成"已完成" |

整部剧、几十上百集、要挂几天的情况用 [scripts/batch-driver2.sh](scripts/batch-driver2.sh)（§10.5）：抽帧/编码和超分是两条车道并行，被守护进程看着，机器重启后自己接着干。

后台批量挂机模板：

```bash
# Mac（caffeinate 防休眠）
nohup caffeinate -is ./scripts/video-restore.sh /path/to/剧名文件夹 \
  > ~/restore_剧名.log 2>&1 &
echo $! > ~/restore.pid

# 看进度
grep -E "DONE|SKIP|\[" ~/restore_剧名.log | tail
```

> 磁盘提醒：`.work` 工作区每集峰值约几十 GB（PNG 输入帧 + JPG 超分帧），保证输出盘有 ~100GB/集 余量。

## 5. Mac 环境

```bash
brew install ffmpeg   # 前提
# realesrgan-ncnn-vulkan：从 Real-ESRGAN 官方 release 取对应平台包解压，
# 放进 ~/gezai_restore/sr_tool/（含二进制 + models/ 全套模型）——本机已就位
# 首次运行若提示"无法验证开发者"：
sudo xattr -d com.apple.quarantine ~/gezai_restore/sr_tool/realesrgan-ncnn-vulkan
```

默认模型已内置在 `scripts/models/`，`x4plus` 等其他模型把官方包里 `models/` 的 `.bin/.param` 拷进 `~/gezai_restore/sr_tool/models/` 即可。

## 6. NVIDIA / 云GPU（AutoDL 等）

脚本检测到 `nvidia-smi` 后自动切到 NVIDIA 调优：`-t 0`（整帧不切 tile）+ `-j 2:2:4`；Linux 缺二进制时自动下载官方 ubuntu 包。

```bash
# AutoDL 开箱流程（选带 CUDA 驱动的镜像，如 PyTorch 基础镜像）：
apt update && apt install -y libvulkan1 unzip
git clone https://github.com/gengshenchen/aimds.git && cd aimds

# 上传原片（或先无卡模式开机传片更省钱，再切有卡）
scp -P <端口> 本地/剧名 root@<主机>:/root/aimds/input/

# 跑（首跑自动下载二进制）
./scripts/video-restore.sh input/剧名文件夹 /root/aimds/out

# 传回成品后随手关机（按秒计费，不停就是烧钱）
scp -P <端口> -r root@<主机>:/root/aimds/out/剧名_fixed ./
```

**成本估算**：整库 329 集 ≈ 2600 万帧 ≈ 3090 上 700 GPU 时；4090 约 350 时 × ¥1.9 ≈ **¥700 全库**。

## 7. 验证成品

```bash
# 分辨率/帧率：16:9 源应为 1920x1080，4:3 源应为 1440x1080
ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 某集_fixed/第01集.mp4

# 成片时长要和原片一致（差 1~2 秒属正常；短了一截 = 片源或成品有问题）
ffprobe -v error -show_entries format=duration -of csv=p=0 原片.mp4 某集_fixed/第01集.mp4

# 成品里不能有零空洞（没写进去的数据）
python3 scripts/holes.py 某集_fixed/第01集.mp4

# 抽同一时间点原片 vs 修复片对比看效果
ffmpeg -ss 00:10:00 -i 原片.mp4 -frames:v 1 /tmp/a.png
ffmpeg -ss 00:10:00 -i 某集_fixed/第01集.mp4 -frames:v 1 /tmp/b.png && open /tmp/a.png /tmp/b.png
```

> 校验**移动硬盘**上的副本时要直读（绕过页缓存），否则读到的是自己刚写进内存的数据，盘上有没有写全并不知道：`dd if=文件 iflag=direct bs=4M | sha256sum`，和源文件的哈希比。

## 8. 排错速查表

| 症状 | 原因 | 解法 |
|---|---|---|
| `vkAllocateMemory failed` / 显存爆 | tile 过大 | `TILE=256 ./scripts/video-restore.sh ...`（NVIDIA 大卡一般不会） |
| `ERROR: 找不到 realesrgan-ncnn-vulkan` | 二进制不在默认位置 | `RE_BIN=/路径/realesrgan-ncnn-vulkan` 或放 `TOOL_DIR` |
| `ERROR: 找不到模型 xxx` | models 目录缺该模型 | 从官方包拷 `.bin/.param` 到 `scripts/models/` 或 `TOOL_DIR/models/` |
| Mac 提示"无法验证开发者" | Gatekeeper | `sudo xattr -d com.apple.quarantine <二进制>` |
| Linux 报 no Vulkan device | 缺 libvulkan1 或驱动 | `apt install libvulkan1`；`nvidia-smi` 确认驱动在 |
| 阶段① `FAIL extract` | 源文件损坏/编码特殊 | 单独处理该集；`ffmpeg -v error -i 文件` 看具体报错 |
| 画面太"糊/塑料"或太锐 | 模型观感不合口味 | `SR_MODEL=realesrgan-x4plus` 切细节版（或换回默认） |
| 集数中断想继续 | —— | 直接重跑同一条命令，自动续 |
| 磁盘爆 | `.work` 峰值大 | 换大容量输出盘；删 `.work` 会丢进度重抽帧 |
| 成品太大/硬盘装不下 | crf17+全额颗粒码率高 | `CRF=20 NOISE_S=2` 重跑（约 -60~70%；44min/集 3.4G→1.4G，输出文件存在不会自动重编码，需先删旧成品） |
| `BAD SOURCE: zero-hole scan: HOLES n` | 原片文件里有没写进去的零空洞（下载/拷贝没完成） | 重新下载或重新拷贝这一集；`python3 scripts/holes.py 文件` 可单独复查（§10.1） |
| `BAD SOURCE: extracted N frames, the source should have M` | 抽到的帧数和原片时长对不上（片源损坏或被截断） | 同上，换片源 |
| `BAD SOURCE: n decoder error line(s)` | 抽帧时 H.264 解码报错：片源中段有损坏，解码器拿上一帧定格顶过去了 | 同上。这种损坏光比时长看不出来（§10.1） |
| 4:3 的老片出来是人被拉宽的 | v3 以前 `scale=854:480` 硬拉 | 用 v3.1 及以后的脚本（等比放进 854×480） |
| 用了 `-x3` 模型但画面大小/效果不对 | v3 以前倍率写死 `-s 4` | 用 v3.1 及以后的脚本（倍率跟模型名走），或 `SR_SCALE=3` |
| 移动硬盘上的成品尾部是一段零 | 拷盘没写完（§10.4） | 删掉重拷；拷完用 §7 的直读哈希核对 |
| 挂机批量停了没人拉起 | 守护用的计划任务带了有效期（30 天）到期 | 重新注册并把有效期设长（§10.5） |

## 9. 本机部署状态（karl 的 Mac）

- 生产版 v2：`~/gezai_restore/restore.sh`（Mac 专用，逻辑与 repo 版一致；**正在跑批次时别改它**，bash 边读边执行）
- repo 版 v3：`scripts/video-restore.sh`（新增 GPU 自动调优/自动下载/目录自适应），当前批次跑完后可整体切到 repo 版
- 2026-11 起：生产转到一台 Windows 机器（WSL2 Ubuntu 22.04 + RTX 4070 Laptop 8G），用批量版 `scripts/batch-driver2.sh`；repo 版单机脚本同步到 v3.2（预检/画幅/落盘校验/4:3 预放大都与批量版 v3.7 一致）

## 10. 2026-12 更新：片源预检、画幅、落盘校验、4:3 流程对比

这一节是 2026-11~12 那一批（311 集 / 12 部，批量版在 RTX 4070 Laptop 上跑了 20 天）之后复盘出来的。脚本改动都进了单机版 v3.1/v3.2 和批量版 v3.6/v3.7，两边行为一致。

### 10.1 片源预检：流水线以前会"照常"做出坏成品

**现象**：311 集全部发布之后才发现有 4 集带硬伤——《万花楼》第 8 集（10:56–11:49 画面定格 53 秒，最后 2 分 21 秒没画面）、第 19 集（中段约 56 秒定格，最后 1 分 17 秒没画面）、《情海断肠花》第 22 集（13:12 约 2 秒）、《恩怨情天》第 28 集（4:23 不到 1 秒）。

**原因**：这 4 集的原片（下载于 10-25）文件里有没写进去的零空洞（64 MiB、32 MiB、1 MiB、128 KiB）。片源坏了，流水线的三个阶段却全部"成功"：

- 空洞在文件中间：解码器丢掉坏帧、拿上一帧定格顶过去，音频原样拷贝 → 帧数是齐的，时长是对的；
- 空洞拖到文件末尾：视频轨比音频轨短一截 → 编码输出的帧数仍然等于"抽到的帧数"。

所以"编码帧数 = 抽到帧数"这种守卫完全拦不住。

**对策**（三项任一不过就跳过这一集，日志写 `BAD SOURCE`，最后汇总并以退出码 1 结束）：

| 检查 | 做法 | 抓什么 |
|---|---|---|
| 零空洞 | 抽帧前 `python3 scripts/holes.py 原片`：连续 256 KiB 以上的零字节算一个空洞（压缩视频里不会有） | 文件没下载/拷贝完整 |
| 帧数 | 抽到的帧数必须 ≈ 视频轨时长 × 帧率（容差 0.5% + 5 帧） | 结尾缺一截 |
| 解码报错 | 抽帧日志里 `Invalid NAL unit size` / `error while decoding` / `missing picture in access unit` / `Error splitting the input` / `corrupt` 的行数必须为 0 | 中段损坏（定格顶过去的那种） |

解码报错这一项拿旧日志校准过：留下的 297 个日志里，只有那 4 集有报错（10、114、11630、7963 行），其余 293 个都是 0 行。

**修法**：重新下载这 4 集原片，和坏原片逐字节比对——空洞之外完全相同——换掉后重跑。

### 10.2 画幅：等比放进目标框，不要硬拉

v3 的 `scale=854:480` 对 4:3 片源（640×480 的老片）是横向拉宽 33%。v3.1 起不再硬拉；v3.2（批量版 v3.7）起 4:3 类片源（宽高比 < 1.5）默认先放大到 854×640 再超分（§10.3 的流程③）：

| 片源 | 清洗阶段的帧 | 超分 ×3 后 | 收尾 |
|---|---|---|---|
| 16:9（1920×1080、1280×720） | 854×480（与 v3 相同） | 2562×1440 | 1920×1080（与 v3 相同） |
| 4:3（640×480） | 854×640（先放大；`PRE43_UP=0` 则是 640×480） | 2562×1920 | 1440×1080 |
| 1.36:1（654×480） | 854×640（横向收约 2%，按 4:3 处理） | 2562×1920 | 1440×1080 |

```text
scale=854:480:force_original_aspect_ratio=decrease:force_divisible_by=2   # 16:9
scale=854:640                                                              # 4:3 类（宽高比 < 1.5），先放大
scale=1920:1080  或  scale=1440:1080                                       # 收尾：宽度按片源类型写死
```

- 16:9 片源的结果与 v3 完全相同（同样还是 854×480 → 1920×1080），和已有批次混在一起看不出差别。
- 收尾宽度要写死，不要靠 `force_original_aspect_ratio` 的取整：2562×1920 放进 1920×1080 时，ffmpeg 4.4 得到 1440，ffmpeg 7 得到 1442。帧序列也一律按方形像素存（`setsar=1`）。

### 10.3 4:3 片源的超分流程对比

用《陈三五娘》第 1 集（640×480，4:3）的 5 帧和一段 12 秒，把六种流程各做一遍，全部带成片同样的收尾滤镜（`ab-compare.sh`）：

| 流程 | 观察 |
|---|---|
| ① 普通放大（lanczos） | 块状压缩痕迹和噪点都在，边缘发毛 |
| ② 清洗后按原尺寸 X3（16:9 批次的做法） | 干净，但偏软：窗棂、字幕笔画、头饰纹样被抹圆 |
| ③ 清洗后先放大到 854×640 再 X3 | 细节明显比 ② 多，边缘干净、基本没有光晕，人脸自然 |
| ④ 清洗后先放大到 960×720 再 X3 | 六者里最锐；高对比边缘（柱子、台标、字）有一圈淡淡的白边 |
| ⑤ 清洗后按原尺寸 `upscayl-lite-4x` | 最平滑，有油画/蜡感，细节反而比 ③④ 少 |
| ⑥ 不清洗直接 X3 | 细节不差，但噪点和块噪都留着 |

**结论：4:3 片源用 ③——2026-12-11 已定为默认（单机版 v3.2、批量版 v3.7：宽高比 < 1.5 的片源自动走 ③）。** 要最锐可选 ④，目前没有做成开关。16:9 片源没有重做对比，仍用 ②，与已发布的 311 集保持一致。

超分这一步的速度（RTX 4070 Laptop，360 帧含模型加载）：

| 输入 | 秒/帧 | 一集 23 分钟（约 41000 帧） |
|---|---|---|
| ② 640×480 → X3 | 0.039 | 约 27 分钟 |
| ③ 854×640 → X3 | 0.064 | 约 44 分钟 |
| ④ 960×720 → X3 | 0.078 | 约 54 分钟 |

每集抽帧约 28 分钟、编码约 64 分钟（§10.6），所以 ③④ 多出来的超分时间完全被盖住，整集耗时不变——没有理由为了省时间用 ②。

### 10.4 落盘校验与"边写边拔"

- 成品先写 `.part`，帧数、零空洞校验通过才改名（单机版）；批量版还要求拷到移动硬盘后 `cmp` 逐字节一致才删本地副本。起因：311 个成品里有 2 个在移动硬盘上的副本尾部带着零。
- **2026-12-10 的事故**：往移动硬盘里替换 4 个原片，脚本拷完、`sha256sum` 校验通过、改了名；硬盘在写第 4 个文件时被拔走。拿回来一看，前 3 个副本大小正确，盘上的内容却不完整——`sha256sum` 读的是页缓存里自己刚写的数据。
  正确做法：写完 `fsync`；校验时用 `dd if=文件 iflag=direct bs=4M | sha256sum` 直读盘；校验通过之前不要拔盘。文件系统被弄脏后用 `chkdsk /f` 修复（它会把丢失的目录项找回在 `FOUND.000`）。

### 10.5 无人值守批量版 `batch-driver2.sh`

单机版一集一集顺着做（抽帧 → 超分 → 编码），GPU 在抽帧和编码时闲着。批量版把 CPU 活和 GPU 活分成两条车道：GPU 超分第 N 集时，CPU 在抽第 N+1 集的帧、编码第 N−1 集。

```bash
# 所有路径都可用环境变量覆盖；下面是默认值
SRC_BASES="/mnt/e/杨丽花 /mnt/e/叶青"      # 片源根目录，每个子文件夹 = 一部剧
OUT_USB=/mnt/e/歌仔戏修复                   # 成品：<剧>_fixed/<集名>.mp4
OUT_LOCAL=/root/out                        # 本地暂存，cmp 通过才拷到 OUT_USB
WORK=/mnt/d/wsl/work                       # 帧序列工作区（放 Windows 盘上，原因见下）
bash scripts/batch-driver2.sh --list       # 只列出待处理的清单
```

| 机制 | 说明 |
|---|---|
| 断点续跑 | 同单机版；超分缺的帧单独补，补不出的复制前一帧顶上 |
| 片源预检 | 同 §10.1；没过的记在 `/root/.bad_sources`，工作目录留 `.bad` 标记 |
| 拷盘校验 | `cmp` 不一致就删掉盘上的副本，下一轮重拷 |
| 试跑 | `/root/.only` 存在时只处理含其中字符串的集（换流程先试一集） |
| 守护 | `keeper.sh` 每 60 秒检查，驱动不在就拉起；keeper 由 Windows 计划任务每 5 分钟兜底（WSL 在最后一个客户端退出后几秒就会被整个回收，裸 `nohup` 留不住） |
| 停止 | `touch /root/.STOP_BATCH` |

踩过的坑：

1. **计划任务的有效期**：注册时带了 30 天的重复有效期，到期后静默停摆，批量跑到一半机器重启就没人拉起。有效期要设长。
2. **WSL 里没有 Vulkan**（NVIDIA 546.01 驱动要 555+ 才有 WSL 的 Vulkan ICD）：`realesrgan-ncnn-vulkan` 只能用 Windows 原生 exe，经一个包装脚本把路径转成 `wslpath -w` 再调。
3. **原生 exe 往 `\\wsl.localhost\…` 写图会大面积失败**（日志里一长串 `encode image ... failed`，而进度百分比照走）：帧序列工作区必须放在 Windows 盘上（`/mnt/d/…`）。RE 的进度百分比只算处理、不算写成败，要看日志里的 `failed` 计数。

### 10.6 实测速度

297 集（16:9 假 1080p 源，24 分钟/集，X3 模型，crf20 + 颗粒 2）的中位数：

| 阶段 | 每集耗时 | 说明 |
|---|---|---|
| 抽帧 | 28 分钟（12–133） | 经 drvfs 往 Windows 盘写约 43000 张 PNG，I/O 受限，约 28 帧/秒 |
| 超分 X3（854×480） | 47 分钟（35–135） | 约 0.066 秒/帧 |
| 编码 | 64 分钟（28–139） | 从 drvfs 读 JPG + lanczos 收到 1080p + 颗粒 + x264 medium |
| **合计** | **94 分钟/集** | 瓶颈在 CPU 车道，GPU 约一半时间空着 |

- 成品约 0.87 GiB / 24 分钟一集。
- 估算新批次：集数 × 94 分钟。第二批 81 集（4 集返修 + 37 段 + 40 集 4:3）约 127 小时。

### 10.7 开一批之前的检查清单

1. 片源逐个过 `holes.py`（批量版会自动做，但提前知道哪几集要重下更省事）。
2. 看片源分辨率：4:3 类默认走流程③（`PRE43_UP=0` 可关）；换片源类型先用 `ab-compare.sh` 看一眼效果再开整批。
3. 成品盘空间：每 24 分钟一集约 0.9 GiB。
4. 批量版：守护的计划任务有效期够长；`.only` 里没留着上一轮的过滤条件。
5. 移动硬盘：写盘期间不要拔，拔之前安全弹出。
6. 跑完抽几集按 §7 核对。
7. 改了脚本先跑 `scripts/restore-test.sh`（不需要 GPU）。
