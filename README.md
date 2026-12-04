<p align="center">
  <img src="assets/logo.png" alt="CamSync Logo" width="128" />
</p>

<h1 align="center">CamSync</h1>

<p align="center">
  <strong>macOS 菜单栏高音质录音 + 相机素材波形自动对齐工具</strong><br/>
  录音、波形采样级对齐、时钟漂移修正、EBU R128 响度归一化（32-bit 浮点不削波）、片尾口令 NG 自动分流，一站完成。
</p>

<p align="center">
  简体中文 | <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/OCBlender/CamSync/actions/workflows/ci.yml"><img src="https://github.com/OCBlender/CamSync/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="https://github.com/OCBlender/CamSync/actions/workflows/docker.yml"><img src="https://github.com/OCBlender/CamSync/actions/workflows/docker.yml/badge.svg" alt="Docker" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT License" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Sonoma-black.svg" alt="macOS 14+" />
</p>

---

## 为什么需要 CamSync？

你是不是刚好有自己的声卡，又暂时不想专门买音频手柄给专业相机的用户！！！

你是不是已经调好了声卡机架，需要用相机录制画面，但同时也自己的声卡录制声音的用户！！！

口播 / 测评 / 教程创作者通常用声卡在 Mac 上录高品质人声，同时用相机（如 Sony a7 系列）录画面。

每次剪辑前都要手动找音轨、打板对齐、拉响度、删废片，非常耗时。

CamSync 把整条链路自动化：

```mermaid
flowchart LR
    A["Mac 声卡长录音<br/>48kHz / 24-bit<br/>每 30 分钟自动分段 WAV"] --> B{"对齐模式"}
    C["相机视频片段<br/>MP4 / MOV / MXF<br/>(FTP / 读卡器目录)"] --> D["两阶段波形对齐<br/>包络粗搜 → 48kHz 采样级精对<br/>+ 时钟漂移修正"]
    B -->|"本地模式<br/>Swift 原生零依赖"| D
    B -->|"NAS 模式<br/>自动上传 WAV → Docker 监听"| D
    D --> E["EBU R128 线性响度归一化<br/>目标 -16 LUFS · 32-bit Float"]
    E --> F{"片尾 NG 语音检测<br/>Apple Speech / faster-whisper"}
    F -->|"正常片段"| G["output/*.MOV<br/>画面无损 · 保留时间码<br/>音轨1=声卡 / 音轨2=机内"]
    F -->|"命中 NG 口令"| H["output/_ng/*.MOV<br/>自动分流废片"]
```

---

## 核心特性

- **任意声卡与任意通道**：基于 CoreAudio，支持任意音频接口（如 Topping M62 Loopback 1/2、Scarlett、Apollo 等），可自由指定左右声道或单声道输入。
- **一直录，不怕忘点开始**：打开 App 自动开始录音，每 5 分钟（可调）无缝分段并上传；退出时自动清理和任何相机视频都对不上的录音段（NAS 上保留 7 天再删，晚到的素材照样能对齐）。
- **防丢分段录音**：48 kHz / 24-bit WAV 无缝分段（`yyyyMMdd_HHmmss.wav`），断电或崩溃也不丢整段；分段时间按采样数连续推算，连录十几个小时也不会被拆成两段。
- **主窗口大按钮**：可调大小的主窗口，大号开始 / 停止按钮、实时电平表、「立即同步」、打开各目录，所有设置都在左侧边栏里；菜单栏图标保留做快捷入口。
- **采样级波形对齐 + 时钟漂移修正**：只在拍摄时间前后的时间窗口内搜索（全天录音也不会误配到几小时外的相似声音），用 200 fps 起音包络粗对齐，最后做 48 kHz 波形互相关精对齐；长片段（≥ 60 秒）自动测量首尾速度差并平滑补偿。
- **32-bit 浮点响度归一化（不削波）**：按 EBU R128 测量综合响度后施加纯线性增益到 `-16 LUFS`，封装为 32-bit Float PCM，彻底避免硬削波。
- **保留索尼拍摄信息**：导出的 `.MOV` 末尾会带上相机原片里的 Sony 拍摄信息（NonRealTimeMeta：S-Log3 / S-Gamut3.Cine、镜头、内嵌 LUT），播放器和剪辑软件能照常自动识别并套 LUT。旧成片可用 `camsync-cli sony-meta` 或 `align.py --backfill-sony-meta` 补写。
- **片尾口令自动分流 NG**：拍摄失误时在片尾说一句"这条作废" / "这条不要"（完全可自定义），自动把废片分流到 `_ng/`，进剪辑软件前就干干净净。
- **本地 / NAS 双引擎**：
  - **Mac 本地模式**：纯 Swift 原生引擎（Accelerate + AVFoundation + Apple Speech），**零外部依赖**，无需安装 ffmpeg 或 Python。
  - **NAS Docker 模式**：多架构镜像（`amd64` / `arm64`），Python + `faster-whisper` 后台监听相机目录，文件传输稳定后自动出片。
- **开箱即用**：首次启动向导、全局快捷键（默认 `⌃⌥R`）、开机自启、中英文界面、Sparkle 自动更新。

---

## 安装

### 方式 1：Homebrew（推荐）

```bash
brew tap OCBlender/camsync https://github.com/OCBlender/CamSync
brew install --cask camsync
```

### 方式 2：直接下载 DMG

前往 [GitHub Releases](https://github.com/OCBlender/CamSync/releases/latest) 下载最新的 `CamSync-x.y.z.dmg`，将 `CamSync.app` 拖入「应用程序」文件夹。

> **关于 macOS Gatekeeper 提示**  
> 当前版本尚未经过 Apple 公证（Notarization）。如果首次打开时系统提示「已损坏」或「无法验证开发者」，在终端执行以下命令即可放行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/CamSync.app
> ```

---

## 快速上手

1. **完成首次启动向导**：打开 CamSync，按向导选择输入声卡与输入通道（例如声卡的 Loopback 1/2）、本地录音目录以及对齐模式（本地 / NAS / 手动）。
2. **录音**：默认开启「一直录」，打开 CamSync 就自动开始录音；也可以在主窗口点大按钮、点菜单栏图标或按全局快捷键 **`⌃⌥R`** 手动开始 / 停止。观察实时电平表确认信号正常。
3. **拍摄视频**：正常用相机录制即可，不需要打板；如果某条拍废了，在结束录制前说一句 **"这条作废"**。
4. **自动对齐**：每段录音写完（默认 5 分钟，或点「立即同步」马上切段）就会处理：
   - **本地模式**：自动扫描相机目录，对齐所有新片段并输出 `.MOV`。
   - **NAS 模式**：自动把 WAV 上传到 NAS 音频目录，由 Docker 容器后台完成对齐与分流。
   - 相机还在录、而对应的录音段还没写完时，这条会等下一段录音到了再处理，不会出一个结尾没声音的成片。
5. **退出时清理**：退出 CamSync 会先上传最后一段，再清理没用的录音段：本机的确认 NAS 上有完整副本后删除，NAS 上的按「没用的录音保留」天数（默认 7 天）删除。相机目录读不到或 NAS 没挂载时不会删任何文件。

---

## 响度策略与 32-bit 浮点无损救回

CamSync 在增益阶段刻意**不做压缩或硬限幅（Limiter）**，只做两件事：

1. 用 EBU R128 测量该片段人声的综合响度（Integrated LUFS），计算纯线性增益（默认目标 `-16 LUFS`，增益上限 `+20 dB`）。
2. 将应用增益后的音频以 **32-bit 浮点（`pcm_f32le`）** 写入 `.MOV`。

**为什么这样做？**
- 说话时偶尔的大动态瞬态（拍桌子、笑声、爆音）在提升到 `-16 LUFS` 后可能会短暂超过 `0 dBFS`。
- 如果是 16/24-bit 定点音频，超过 `0 dBFS` 的部分会被永久削平失真；而 **32-bit 浮点音频没有 0 dBFS 硬上限**。
- 导入 **DaVinci Resolve / Final Cut Pro / Premiere Pro** 后，只要把该片段的音量拉低几个 dB 或挂一个限制器，所有超过 `0 dBFS` 的波峰都会**完整无损地恢复回来**，同时保留最干净的原始动态供后期调音。

> 如果下游工作流只支持 24-bit 定点音频，可在设置中将输出格式切换为 `24-bit PCM`（Docker 端设置 `OUTPUT_FORMAT=pcm24`）。

---

## 目录结构与输出说明

典型目录布局（本地或 NAS 共享目录均可）：

```text
camera_folder/
├── C0001.MP4                  # 相机原片（支持 .MP4 / .MOV / .MXF）
├── C0002.MP4
├── _audio/                    # Mac 录制的 WAV 分段（也可放在独立目录）
│   ├── 20261130_140000.wav
│   └── 20261130_143000.wav
└── _synced/                   # 对齐后的成片输出目录
    ├── C0001.MOV              # 正常片段
    ├── sync_report.csv        # 每次对齐的详细指标（偏移、相关度、漂移、响度、NG 识别文本）
    └── _ng/
        └── C0002.MOV          # 命中 NG 口令的废片
```

**输出 `.MOV` 规格：**
- **视频轨**：无损直通（Pass-through / Copy），不重新编码、零画质损失，自动保留原始时间码（Timecode）与文件修改时间。
- **音轨 1（默认）**：对齐后的高音质声卡录音（48 kHz，32-bit Float 或 24-bit PCM）。
- **音轨 2（可选备份）**：相机机内原声（无损复制），可在设置或 `KEEP_CAMERA_AUDIO=0` 中关闭。

---

## NG 废片口令分流

拍摄过程中如果一条没录好，只需在停机前的最后几秒（默认 6 秒）说出任意一条 NG 口令：

- 默认口令：`这条作废`、`这条不要`、`这段作废`、`这段不要`、`这个作废`、`这个不要`
- 可在 **设置 → NG 检测**（或 Docker 环境变量 `NG_PHRASES`）中任意增删，支持中文、英文（如 `cut this`, `bad take`）等。
- **识别源**：基于已经对齐好的清晰 Mac 录音识别，准确率远高于机内远场录音。
  - Mac 本地模式使用系统自带的 **Apple Speech**（离线识别）。
  - NAS Docker 模式使用 **faster-whisper**（默认 `base` int8 模型，空闲时自动释放内存）。

---

## NAS / Docker 部署

如果你想让群晖（Synology）、TrueNAS、Unraid 或家用服务器 24 小时监听相机 FTP 目录并自动出片，请直接使用官方多架构镜像：

```text
ghcr.io/OCBlender/camsync:latest
```

详细配置（含群晖 Container Manager 教程、`PUID`/`PGID` 权限、环境变量表、群晖内核 `cpus:` 注意事项以及 `RUN_ONCE=1` 单次运行）请参阅：

- **[Docker / NAS 部署指南](docker/README.md)**
- **[compose.example.yaml](docker/compose.example.yaml)**

---

## 命令行使用（CLI）

### Swift CLI (`camsync-cli`)

源码构建后可使用 `camsync-cli` 进行脚本化对齐或诊断，与菜单栏 App 共用配置文件 `~/Library/Application Support/CamSync/settings.json`：

```bash
swift run camsync-cli --help
```

### Python / Docker CLI (`docker/camsync/align.py`)

```bash
python3 docker/camsync/align.py \
  --video-dir /path/to/camera \
  --audio-dir /path/to/audio \
  --out-dir /path/to/synced \
  --target-lufs -16 \
  --ng
```

支持 `--dry-run`（仅分析不写视频）、`--force`（覆盖重算）、`--only "C0*.MP4"`（通配符过滤）、`--output-format pcm24`、`--no-camera-audio` 等参数。

---

## 常见问题（FAQ）

**Q：相机时间和 Mac 时间差了几分钟甚至跨了时区，还能对齐吗？**  
A：可以。默认匹配时间窗口为 `±120 分钟`（可在设置或 `WINDOW_MIN` 中调整），只要落入窗口内，波形互相关会精确找到真实位置。窗口也决定了搜索范围和「一直录」清理时哪些录音算有用：相机时间和 Mac 对准时（差几秒）建议设成 5–10 分钟，越小越不容易误配。NAS 部署时建议把容器 `TZ` 设成与 Mac 一致的时区。

**Q：一直录好几个小时，声音会不会越录越偏？**  
A：不会。每条视频都是单独在录音里定位的，录音总长度不影响结果；需要补偿的只有单条视频内部相机与声卡的时钟差（见下一条）。分段文件名按「首段开始时间 + 已录采样数」推算，长时间录制也不会累积误差。

**Q：如果相机录了一段很长的视频（比如 1 小时），会不会越到后面越不同步？**  
A：不会。对 ≥ 60 秒的片段，CamSync 会在片头和片尾各做一次 48 kHz 采样级精对齐，测出相机与声卡晶振的微小速度差（ppm），并在渲染时通过平滑交叉淡化自动补偿漂移。算法细节见 [docs/how-it-works.md](docs/how-it-works.md)。

**Q：必须先开 CamSync 录音再拍相机吗？**  
A：只要相机拍摄的时间段与 Mac 录音有重叠（哪怕片段首尾有一小截落在录音外，也支持至少 50% 重叠），都能自动对齐；范围外自动补静音。

**Q：支持哪些相机和音频接口？**  
A：任何输出 `.MP4` / `.MOV` / `.MXF` 且带机内参考音轨的相机（Sony、Canon、Nikon、Panasonic、Fuji、DJI 等），以及任何被 macOS CoreAudio 识别的 USB / 雷电 / 虚拟声卡。

---

## 隐私说明

- **100% 本地 / 自托管**：所有录音、视频处理与语音识别均在你的 Mac 或自有 NAS 上离线完成，不上传任何音视频或元数据到第三方服务器。
- **无埋点、无遥测**：CamSync 不包含任何分析统计 SDK。仅在你启用自动更新检查时，会通过 Sparkle 访问 GitHub Pages 上的 `appcast.xml`；NAS 模式首次启用 `faster-whisper` 时会从 HuggingFace 下载开源模型并缓存在本地 `/cache`。

---

## 从源码构建

需要 **macOS 14 (Sonoma)+** 与 **Xcode 15.3+ / Swift 5.10+**。

```bash
git clone https://github.com/OCBlender/CamSync.git
cd CamSync

# 编译与测试
swift build
swift test

# 打包 CamSync.app、ZIP 与 DMG（输出到 dist/）
VERSION=1.0.0 scripts/build_app.sh
```

更多算法原理请参阅 [docs/how-it-works.md](docs/how-it-works.md)，参与贡献请参阅 [CONTRIBUTING.md](CONTRIBUTING.md)。

---

## 许可证

本项目基于 [MIT License](LICENSE) 开源。
