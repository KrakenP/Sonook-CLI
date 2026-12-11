# Sonook Mac · 听澜

在 Apple Silicon Mac 上把中文 TXT、Markdown 或 EPUB 书稿制作成多人有声书。打开听澜先到书架，点一本书进入它的工作台。书稿、角色参考音和生成的音频都留在本机。

![听澜真机书架，三本原创样书及各自的制作状态](screenshots/shelf.png)

## 第一次安装

1. 下载 **[Sonook 1.1.0 for Apple Silicon](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.1.0/Sonook-1.1.0-arm64.dmg)**，打开 DMG，将 **Sonook** 拖入「应用程序」。支持 macOS 14 或更新版本。安装包带有 Swift / Metal 推理引擎。使用 9B 组合可以直接从这里开始。
2. 从「应用程序」打开 Sonook。本发行包采用临时签名，未经 Apple 公证。如果 Gatekeeper 拦截，请先确认下载来源及发布页的 SHA-256，再按 Apple 的指引在「系统设置 → 隐私与安全性」批准此次打开。[Apple 安装说明](https://support.apple.com/zh-cn/102445)
3. 首次引导会显示芯片、统一内存和书库所在磁盘的可用空间。分别选「文本分析」和「配音导演」，再点击「下载所选模型」。两处共用一个模型时只下载一份。可以先看书架，在「帮助」重开引导或硬件配置指引。
4. 在书架点「导入书稿」，也可以将文件拖进窗口。导入后就能浏览章节。模型就绪后，点开角色，听它朗读书中原句，再开始逐章录制。

![首次使用引导读取真实 Mac 配置并展示模型选择](screenshots/hardware.png)

## 单书工作台

左边是当前书的章节。点已完成的一章即可播放，点正文中的句子可以跳到它的音频。后续章节可以继续制作。返回书架可打开其他书并查看正在进行的制作。

![单书工作台的章节列表、原文、说话人及播放控件](screenshots/workbench.png)

在「角色音色」试听或调整角色的声音。已锁定的角色需要先主动解锁。局部重录可以仅更新受影响的片段。每本书单独保存自己的模型和声音设置。

![深色主题中的角色声卡、声线锁定及试听按钮](screenshots/cast.png)

在「导出位置 → 选择导出位置」选一个文件夹，听澜会在其中创建本书专属子目录，拷入已经完成的章节，后续生成或重做的章节也输出到这里。书库保留可播放的原件。移走外接磁盘后仍可在书库收听，重新接好后按章节导出可再交付。书封的快捷菜单提供按章导出 M4A、M4B 或 WAV，以及发布到配对设备的同步书库。

## 本地模型和硬件

「设置 → 本地模型」可以分别更换新书的文本分析模型和配音导演。文本模型整理本章角色和前文信息，导演为台词分配说话人、语气，并在智能档选择配音引擎。旧书续做沿用导入时的选择。可选 ModelScope 或 Hugging Face 下载并校验文件，也能登记已有模型目录。初始下载需要网络，书稿的推理和合成都在本地。

| 模型 | 工作内容 | 下载量约 |
| --- | --- | ---: |
| Qwen3.5 9B 4-bit | 文本分析或导演，使用 App 自带的 MLX 引擎 | 5.5 GiB |
| Qwen4 35B-A3B oQ4e MTP | 文本分析或导演，另需带 Qwen4 MTP 支持的 oMLX 及其本地 Python 运行环境 | 32.8 GiB |
| Breeze TTS 2 8-bit | 角色参考音、智能档的特殊情绪对白 | 4.3 GiB |
| VoxCPM2 8-bit | 旁白、智能档的普通对白 | 3.3 GiB |
| Qwen3 ASR | 转写生成的音频，配合原文做质检 | 4.5 GiB |
| Qwen3 TTS VoiceDesign | 较早的制作工作流使用的可选定声模型 | 4.4 GiB |

两种语言岗位都用 9B 时，智能档四项权重合计约 **17.6 GiB**；书稿、制作缓存和导出的音频另占空间。指引按当前内存预算和可用运行环境估算，具体峰值随任务而变。Breeze 模型权重遵循其研究及非商业许可。[Breeze 模型许可](https://huggingface.co/mlx-community/Breeze-TTS-2-mlx-8bit)

![本地模型设置，包含两个语言岗位、配音档位和按需下载](screenshots/models.png)

## 性能和续做

接电的 M5 Max（64 GB）用智能档从空书库制作同一组十章，共 686 个片段。带中断修复的基线首章可播放耗时 **14 分 12 秒**，十章 **49 分 56 秒**。启用 VoxCPM2 批处理及 Qwen4 MTP 后，首章 **13 分 34 秒**，十章 **40 分 21 秒**，十章耗时减少 **19.2%**。这组数据对应 Qwen4 组合。导演漏填对白时，听澜会补问缺失的台词；暂停后可以从检查点续做。

## 书库和设备同步

Mac App 和 CLI 默认共享 `~/Sonook`。可以在「设置 → 存储与工作区」更换书库位置。在「设备与同步」配对 iPhone 后，可将完成的版本发布到同步书库，在 iPhone 和 CarPlay 收听。局域网同步需主动开启并完成配对。

## English quick start

Download the Apple Silicon DMG from the release page and drag Sonook into Applications. On first launch, follow the hardware guide, pick a model for text analysis and one for dialogue direction, and download the selected set. Qwen3.5 9B runs with the bundled runtime. Import a Chinese manuscript, open its cover on the bookshelf, audition the voices and start production. Each book can deliver finished chapters to a folder of your choice.
