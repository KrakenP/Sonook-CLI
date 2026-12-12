# Sonook CLI（听澜）

[English](README.md)

[![CI](https://github.com/KrakenP/Sonook-CLI/actions/workflows/ci.yml/badge.svg)](https://github.com/KrakenP/Sonook-CLI/actions/workflows/ci.yml) [![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE) ![Apple Silicon](https://img.shields.io/badge/macOS-14%2B-black) ![Swift](https://img.shields.io/badge/Swift-6.3%2B-orange)

**听澜**能把中文小说做成多人有声书。先听听主角和旁白的声音，喜欢就接着录。哪一句读得不对，单独重录那一句就好。

[下载听澜 Mac 版](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-arm64.dmg) · [《灯塔来信》演示 · 38 秒静音字幕版](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-demo.mp4) · [安装和选模型](docs/mac/README.md)

[![打开《灯塔来信》，点一句台词开始听](docs/mac/screenshots/demo.gif)](docs/mac/README.md)

这个仓库里有听澜的 Swift 引擎和命令行工具 `sonook`。在终端里，你可以只做指定的几章，查看每句台词的说话人和质检结果，也可以从上次停下的地方继续制作。Mac 版和命令行工具默认共用一个书库。

## 可以做什么

- **有声书**　导入 TXT、Markdown 或 EPUB，给每个角色选定声音。录完后听澜会回听并核对原文。可导出 M4A、带章节标记的 M4B 或 WAV。
- **音景**　人物走到屋外时加进雨声，开口说话时把雨声调低。人声单独留一份，方便以后重新混音。
- **广播剧**　有改编授权的作品，可以在项目中开启改编，把叙述和对白整理成分场剧本。每句台词都能回到原文核对。
- **播客**　用自己的笔记做一期独白或双人对谈。想核对某个说法，顺着引用就能找到那段笔记。
- **跨设备收听**　配对播放器后，按章下载 `.audiopack`，同步收听进度。边听边提问时，还可以让回答只用已经听过的内容。

```mermaid
flowchart LR
    CLI[sonook CLI] --> SDK[EngineSDK]
    SDK --> N[Import, analyze, direct]
    SDK --> W[WorkflowKit]
    W --> R[ModelRuntime / local MLX providers]
    SDK --> S[StorageKit / SQLite and assets]
    SDK --> A[AudioRenderKit / AVFoundation]
    SDK --> D[DistributionKit]
    D --> P[.audiopack]
    SDK --> H[EngineServer]
    H --> C[Paired playback client]
```

CLI 与 Swift 客户端调用同一套应用服务。AudioCore 定义共享契约，ModelRuntime 分阶段加载模型，WorkflowKit 在片段之间保存检查点。[技术架构](ARCHITECTURE.md)

## Apple Silicon 实测

测试机为 Apple M5 Max，配备 64 GiB 统一内存。RTF 是合成耗时与生成音频时长之比。表中的百章压测使用测试音频，测量任务调度、持久化和恢复时间。

| 测试场景 | 实测结果 |
|---|---|
| VoxCPM2-8bit 锁定参考音色，48 kHz，20 段 | 稳态 RTF **0.219**，约为实时速度的 **4.57 倍**。MLX 峰值 **7.46 GiB**，进程物理内存峰值 **9.50 GiB**。[P0 基准](Benchmarks/p0-baseline.md) |
| 真机 GPU 连续制作 5 章、97 段 | RTF **0.21–0.24**。分阶段进程物理内存峰值为 Qwen3.5-9B **5,623 MiB**、VoiceDesign **10,784 MiB**、VoxCPM2 **10,332 MiB**、ASR **4,305 MiB**。[长篇验收](docs/adr/0004-p3-long-form-reliability.md) |
| GPU 推理中收到 `SIGKILL` 后恢复 | 新进程跳过全部 **8** 个已提交检查点。缺失、损坏、孤立资产均为 **0**。[强制退出与恢复记录](docs/adr/0004-p3-long-form-reliability.md) |
| 100 章、1,500 段，注入 4 次瞬时故障 | 共 **2.070 秒**，含完成 400 个检查点后的取消和重新打开工作区。1,500 个 WAV 的哈希全部通过校验。[压力测试](docs/adr/0004-p3-long-form-reliability.md) |
| 已记录的测试基线 | 11 个测试目标共 **175 项单元测试**，另通过 **8 项**真实回环客户端联调。[P5 验收](docs/adr/0006-p5-server-distribution-and-sync.md) |

## 安装并制作第一章

需要 Apple Silicon Mac、macOS 14 或更高版本，以及提供 Swift 6.3 或更高版本和 Metal Toolchain 的完整 Xcode。进入 **发行版源码根目录**执行以下命令。首次构建时，SwiftPM 会获取锁定版本的依赖。

```sh
git clone https://github.com/KrakenP/Sonook-CLI.git
cd Sonook-CLI
xcodebuild -downloadComponent MetalToolchain
./scripts/install.sh
export PATH="$HOME/.local/bin:$PATH"
sonook --version
sonook doctor
```

把上面的 PATH 设置加入 shell 启动文件，新终端就能找到 `sonook`。默认安装前缀为 `~/.local`，也可以用 `./scripts/install.sh --prefix <目录>` 指定位置。卸载时运行 `./scripts/uninstall.sh`，使用与安装相同的前缀。常规卸载会保留工作区、导出文件和本地权重。

在开发分支上，也可以运行 `swift build -c release` 和 `export PATH="$PWD/.build/release:$PATH"`，直接使用源码目录中的 CLI。尚未包含安装脚本的版本也能使用下方的分步制作命令。

用下面的命令可以从 ModelScope 下载并自动注册推荐模型。要从 Hugging Face 下载，加上 `--source huggingface`。中断后重跑同一命令即可续传。模型默认保存在 `<工作区>/models/<模型 ID>/`，也可以用 `--out <目录>` 指定模型目录。

传统 CLI 工作流使用第一条命令，Mac 智能档使用第二条，两者共享 VoxCPM2 与 ASR。

```sh
for slot in llm vd tts asr; do sonook model download "$slot" || break; done
for slot in qwen4 breeze tts asr; do sonook model download "$slot" || break; done
```

如果本机已有权重，可以直接注册现有目录。各目录应包含模型配置、相应 Provider 需要的分词器文件和权重。[模型来源与许可](docs/THIRD_PARTY_LICENSES.md)

```sh
models="$HOME/Models"
sonook model register --id qwen3.5-9b --kind llm --provider mlx-swift-lm --path "$models/Qwen3.5-9B-4bit"
sonook model register --id qwen3-vd --kind tts --provider qwen3-tts-voice-design --path "$models/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16"
sonook model register --id voxcpm2-8bit --kind tts --provider voxcpm2-mlx --path "$models/VoxCPM2-8bit"
sonook model register --id qwen3-asr --kind asr --provider qwen3-asr-mlx --path "$models/Qwen3-ASR-1.7B"
sonook model list
```

Mac 版支持在设置中添加本地模型。新书可分别选择 Qwen3.5 9B 或 Qwen4 35B-A3B 进行文本分析与逐句导演，续做沿用本书原先的选择。智能档中，Breeze TTS 2 负责角色参考音和特殊情绪对白，VoxCPM2 负责旁白和普通对白。可先听角色朗读书中原句，再确认录制；一章完成即可播放。Breeze 权重采用 BreezeBlue 研究与非商业许可。[分章制作与实测](docs/adr/0008-guided-book-production.md)

直接把任意 TXT、Markdown 或 EPUB 文件传给 `sonook`，它会在原文同级创建 `<书名>_sonook/` 文件夹（可用 `--out <目录>` 覆盖），自动识别「卷 + 章」层级结构并按五阶段实时显示进度，默认逐章导出通用可播的 M4A（检测到分卷时自动按 `01_第一卷_xxx/001_第一章_xxx.m4a` 分目录归档，无分卷时直接平铺逐章存放），同时生成时间轴、角色声卡和 `verify-report.json`。重复执行同一命令会自动续跑已有工程，复用已完成的分析与合成缓存。

```sh
sonook Tests/AudioCoreTests/Fixtures/p0-unit-sample.txt
```

也可以按需指定章节范围、切换 `--single-file`（合并单文件）或 `--merge-volume`（按卷合并）、选择 `--format m4b` / `wav`、开启 `--strict-review` 严格拦截、绑定外部旁白干声参考（`--narrator-ref-audio` + `--narrator-ref-text`），或用 `sonook build` 将成品统一放进 `~/Sonook` 工作区：

```sh
book=Tests/AudioCoreTests/Fixtures/p0-unit-sample.txt
sonook "$book" --chapters 1-2 --publish
sonook "$book" --single-file --format m4b
sonook build "$book" --name "Ferry Bells" --chapters 1 --format m4b --publish
```

完成后会打印输出目录和成品路径。同音字等轻微 ASR 差异会记入 `verify-report.json` 供抽检，加上 `--strict-review` 可要求逐项审核。按章导出时，构建结束后会写出所有已就绪章节，并列出仍受阻的片段和处理命令。合并音频和发布 AudioPack 都需要所选章节全部通过相应审核。

### 分步制作

如果想在合成前检查剧本，可以单独新建一个项目，逐步执行。示例用 Python 3 从 JSON 中取出 ID，也可以从 CLI 输出中手动复制。

```sh
book=Tests/AudioCoreTests/Fixtures/p0-unit-sample.txt
project=$(sonook project create --name "Ferry Studio" --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["project_id"])')
sonook import "$book" --project "$project"
sonook chapter list --project "$project"
sonook analyze --project "$project" --chapters 1 --llm qwen3.5-9b
sonook script show --project "$project"
sonook generate --project "$project" --chapters 1 --audition-tts qwen3-vd --main-tts voxcpm2-8bit --asr qwen3-asr --run
sonook review list --project "$project" --chapters 1
sonook verify --project "$project" --chapters 1 --save-report
```

如果有片段待审核，可以用 `sonook segment regenerate <segment-id> --project "$project"` 单独重录。试听后决定接受的片段，可用 `sonook segment approve <segment-id> --project "$project" --note "已试听确认"` 留下审核记录。重新验证通过后即可导出。

```sh
sonook export --project "$project" --chapters 1 --format m4a
sonook project path "$project"
```

`sonook export` 默认给每个选中章节各写一份音频和时间轴，有分卷时放进对应卷目录。用 `--merge-volume` 按卷合并，用 `--single-file` 合并为一个文件。`--out` 传入音频文件名时默认合并，显式指定 `--per-chapter` 或 `--merge-volume` 时则将该路径作为目录。加上 `--allow-soft-review` 可以放行轻微质检差异，严重缺陷仍会阻止导出。

重复导出时，使用默认作者和旁白的干声章节通过校验后会复用原文件，保留修改时间。CLI 对复用的文件显示 `Skipped unchanged`，JSON 报告中会包含 `reused_existing: true`。

### 到哪里找成品

```text
~/Sonook/
├── sonook.sqlite
├── assets/<kind>/<sha256>.<ext>
├── models/<model-id>/
├── .tmp/
└── outputs/<title>__<project-id>/
    ├── audiobooks/
    ├── characters/
    ├── reports/
    └── releases/
```

数据库保存项目、模型注册记录和任务状态。按内容哈希保存的内部资产包含私有制作素材。项目输出目录里有可收听的成品与时间轴、人物卡、审核报告和带版本的发行包。可以通过 `--workspace <目录>` 或环境变量 `SONOOK_WORKSPACE` 更换工作区。

运行 `sonook project delete <项目 ID>` 会删除项目和它在工作区内的输出，加上 `--keep-outputs` 可以保留这些导出文件。原稿、原稿旁的成品目录和其他项目共用的资产都会保留。运行 `sonook model remove <模型 ID>` 可以注销模型，权重文件会保留在磁盘上。

## 在本机发布并连接播放器

用上面的项目发布已经通过质检的章节，然后校验发行包。`publish` 将目录写入本机并登记在发行清单中。在同一工作区启动服务。

```sh
pack=$(sonook publish --project "$project" --chapters 1 --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["output_path"])')
sonook pack verify "$pack" --json
sonook releases list --project "$project"
sonook serve
```

保持服务运行，在第二个终端检查服务状态并生成配对码。

```sh
curl -fsS http://127.0.0.1:8765/v1/health
sonook server pair-code --scopes catalog:read,media:download,playback:sync --json
```

播放器将挑战 ID、配对码和设备名称发给 `POST /v1/pair/confirm`，随后用返回的 Bearer 令牌读取发行清单、通过 HTTP Range 分章下载，并提交离线期间的播放事件。运行 `sonook server devices` 可查看配对设备，用 `sonook server revoke <device-id>` 可撤销访问。[开放格式与客户端协议](docs/specs/audiopack-v1.md) · [安全与漏洞报告](SECURITY.md)

## 项目文档

[路线图](ROADMAP.md) · [版本说明](CHANGELOG.md) · [贡献与测试](CONTRIBUTING.md) · [第三方及模型许可](docs/THIRD_PARTY_LICENSES.md) · [Apache-2.0 许可证](LICENSE)
