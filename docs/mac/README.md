# 听澜 · Sonook for Mac

> “你看，邮戳是明天的。”
>
> “那就先别拆。等到明天，让写信的人亲手来开。”

这是《灯塔来信》里阿岚和老周的两句对白。在听澜里，点一句就能从那里听。点老周的名字，可以听听他换一种嗓音说这句话是什么感觉。

听澜能把中文小说做成多人有声书。导入 TXT、Markdown 或 EPUB，给角色挑好声音。第一章录完就能听，余下的章节在 Mac 上接着录。

**[下载听澜 1.2.0](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-arm64.dmg)**　·　[《灯塔来信》演示 · 38 秒静音字幕版](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-demo.mp4)　·　[更新说明](https://github.com/KrakenP/Sonook-CLI/releases/tag/mac-v1.2.0)

Apple Silicon · macOS 14 或更高版本

[![从书架打开《灯塔来信》，点击台词播放，再查看阿岚的声音](screenshots/demo.gif)](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-demo.mp4)

## 先听一段

打开书稿，在「角色音色」里听每个角色读自己的台词。觉得老周说话太快？解锁他的声音，改一改描述，再用同一句话试听。选好以后锁定，点「开始逐章生成」。

![打开角色音色，查看阿岚的台词和声音](screenshots/cast.png)

## 边读边听

点正文里的任意一句，播放就从那里开始。往前翻几段看看，页面会等你读完。点「回到朗读处」，文字就跟着声音继续走。遇到标有「待复核」的句子，可以单独听一遍，再决定保留还是重录。

![第一章《雨停以前》，正在读到的句子随声音高亮](screenshots/workbench.png)

回到书架，下次点「继续收听」就能接着听。书多了按 **⌘F** 搜书名，打开书后用同一个快捷键搜章名或章号。

![书架顶端显示上次听到的章节和时间](screenshots/shelf.png)

| 想做什么 | 快捷键 |
| --- | --- |
| 播放或暂停 | 空格 |
| 上一句、下一句 | ⌘↑、⌘↓ |
| 上一章、下一章 | ⌥⌘↑、⌥⌘↓ |
| 显示或收起角色栏 | ⇧⌘C |
| 返回书架 | ⌘[ |
| 按默认格式导出 | ⌘E |

## 第一次安装

打开 [DMG](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-arm64.dmg)，把 Sonook 拖到「应用程序」。升级时先退出旧版，再替换应用。原来的书库、角色声音和制作进度继续使用。

首次打开时，听澜会根据内存和磁盘空间推荐模型。想先做一本书试试，可以把「文本分析」和「配音导演」都设为 **Qwen3.5 9B**，配音选「智能」。两个选项共用同一份模型，整套下载约 **17.6 GiB**。录好的章节还需要额外空间。

![首次使用时查看内存、磁盘空间和建议模型](screenshots/hardware.png)

到「设置 → 本地模型」可以切换下载源、暂停和继续下载，或添加已有模型目录。分析模型负责整理人物和故事，导演负责每句台词由谁说、怎么说。想让同一段对白有更多表演变化，可以试试「质量」档。新设置用于下一本书。

![在本地模型设置中选择分析和导演模型，查看配音与质检模型](screenshots/models.png)

<details>
<summary>各个模型做什么，要下载多大？</summary>

| 模型 | 用途 | 下载量约 |
| --- | --- | ---: |
| Qwen3.5 9B | 文本分析或配音导演，用应用自带的引擎运行 | 5.5 GiB |
| Qwen4 35B-A3B MTP | 文本分析或配音导演，另需支持 Qwen4 MTP 的 oMLX 和本地 Python 环境 | 32.8 GiB |
| Breeze TTS 2 | 给角色定声，演绎对白。质量档也用它读旁白 | 4.3 GiB |
| VoxCPM2 | 读旁白和普通对白，质量档可省去 | 3.3 GiB |
| Qwen3 ASR | 回听录音，对照原文找出可能的错读和漏读 | 4.5 GiB |

早期用 VoiceDesign 定声的书，可以在「旧书定声模型」里找到它。Breeze 权重适用[研究及非商业许可](https://huggingface.co/mlx-community/Breeze-TTS-2-mlx-8bit)。

</details>

## 把录好的书带走

右上角的「导出」可以按章保存 M4A、M4B 或 WAV。选好导出位置后，已经完成和之后录好的章节都会放进这本书的文件夹。Mac 书库里也留有一份，拔掉移动硬盘仍能听。

书稿和配音在本机处理。Mac 应用和命令行工具默认共用 `~/Sonook`，可以在「设置 → 存储与工作区」换位置。要在 iPhone 或 CarPlay 上听，在「设备与同步」配对，再右键点书封发布到同步书库。

安装包采用本地签名，未经 Apple 公证。[发布页](https://github.com/KrakenP/Sonook-CLI/releases/tag/mac-v1.2.0)提供 SHA-256 校验值。遇到 macOS 安装提示时可参考 [Apple 说明](https://support.apple.com/zh-cn/102445)。

## In English

Turn a Chinese novel into a multi-voice audiobook on your Mac. Open the [Apple Silicon installer](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-arm64.dmg) and drag Sonook into Applications. Choose Qwen3.5 9B for both language tasks to get started. Import a manuscript, listen to the cast read a few lines, then start recording. Click a sentence to hear it, or export the chapters to take them with you.
