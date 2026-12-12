# Sonook CLI (听澜)

[简体中文](README.zh-CN.md)

[![CI](https://github.com/KrakenP/Sonook-CLI/actions/workflows/ci.yml/badge.svg)](https://github.com/KrakenP/Sonook-CLI/actions/workflows/ci.yml) [![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE) ![Apple Silicon](https://img.shields.io/badge/macOS-14%2B-black) ![Swift](https://img.shields.io/badge/Swift-6.3%2B-orange)

**Sonook** turns a Chinese novel into an audiobook on your Mac. Give each character a voice, listen to a chapter, and record another take of a single line without redoing the rest of the book.

[Download Sonook for Mac](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-arm64.dmg) · [Watch the demo · 38 seconds, silent with Chinese captions](https://github.com/KrakenP/Sonook-CLI/releases/download/mac-v1.2.0/Sonook-1.2.0-demo.mp4) · [Mac setup guide](docs/mac/README.md)

[![Reading and listening to a chapter in Sonook for Mac](docs/mac/screenshots/demo.gif)](docs/mac/README.md)

This repository contains the Swift engine and the `sonook` command-line tool. Use the CLI to make a book chapter by chapter, inspect the script, or pick up a batch after a break. The Mac app and CLI share the same local library.

## What you can make

- **Audiobooks.** Import TXT, Markdown or EPUB, choose a voice for each character and check the finished recording against the text. Export M4A, M4B with chapter markers, or WAV.
- **Soundscapes.** Bring up the rain when a scene moves outside and lower it under the dialogue. Keep a clean copy of the voices for later edits.
- **Audio drama.** Enable adaptation for a story you have permission to adapt. Turn narration into scenes and trace each line back to the manuscript.
- **Podcasts.** Make a solo episode or a conversation between two hosts from your notes. Follow the citations back to the source.
- **Listening on other devices.** Pair a player, transfer chapters as an `.audiopack` and resume where you left off. You can limit answers about the story to the chapters the listener has heard.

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

The CLI calls the same application services available to Swift clients. AudioCore defines shared contracts. ModelRuntime loads providers in stages, and WorkflowKit checkpoints work between segments. [Architecture](ARCHITECTURE.md)

## Measured on Apple Silicon

Apple M5 Max, 64 GiB unified memory. RTF is synthesis time divided by generated audio duration. The stress test below measures scheduling, persistence and recovery with fixture audio.

| Measurement | Result |
|---|---|
| 48 kHz VoxCPM2-8bit with a locked reference voice, 20 segments | Steady-state RTF **0.219** (4.57× real time). MLX peak **7.46 GiB**, peak process footprint **9.50 GiB**. [P0 benchmark](Benchmarks/p0-baseline.md) |
| Five chapters, 97 segments, real GPU generation | RTF **0.21–0.24**. Peak process footprints were Qwen3.5-9B **5,623 MiB**, VoiceDesign **10,784 MiB**, VoxCPM2 **10,332 MiB**, ASR **4,305 MiB**. [Long-form gate](docs/adr/0004-p3-long-form-reliability.md) |
| Recovery from `SIGKILL` during GPU inference | Restart skipped all **8** committed checkpoints. **0** missing, corrupt or orphaned assets. [Recovery run](docs/adr/0004-p3-long-form-reliability.md) |
| 100 chapters / 1,500 segments, four injected retries | **2.070 s** including cancellation after 400 checkpoints and reopening the workspace. All 1,500 WAV hashes verified. [Stress test](docs/adr/0004-p3-long-form-reliability.md) |
| Published test baseline | **175 unit tests** across 11 targets, plus **8** live loopback client checks. [P5 acceptance](docs/adr/0006-p5-server-distribution-and-sync.md) |

## Install and make your first chapter

Use an Apple Silicon Mac, macOS 14 or later and a full Xcode installation that provides Swift 6.3 or later and the Metal Toolchain. Run these commands from the root of a **release checkout**. SwiftPM fetches the pinned build dependencies on first build.

```sh
git clone https://github.com/KrakenP/Sonook-CLI.git
cd Sonook-CLI
xcodebuild -downloadComponent MetalToolchain
./scripts/install.sh
export PATH="$HOME/.local/bin:$PATH"
sonook --version
sonook doctor
```

Add the PATH line to your shell profile for future sessions. The default prefix is `~/.local`. Use `./scripts/install.sh --prefix <dir>` for a different location. To uninstall, run `./scripts/uninstall.sh` with the same prefix. A normal uninstall preserves your workspace, exports and local weights.

For a development checkout, run `swift build -c release` and `export PATH="$PWD/.build/release:$PATH"` to use the CLI in place. The individual production commands below also work on a checkout that predates the installer.

Download and register the recommended models from ModelScope with the commands below. To use Hugging Face, add `--source huggingface`. Repeating a command resumes an interrupted download. The default destination is `<workspace>/models/<model-id>/`. Use `--out <dir>` to choose the model directory.

For the classic CLI workflow use the first command. For Mac Smart dubbing use the second. The two workflows share VoxCPM2 and ASR.

```sh
for slot in llm vd tts asr; do sonook model download "$slot" || break; done
for slot in qwen4 breeze tts asr; do sonook model download "$slot" || break; done
```

If the weights are already on disk, register the existing directories. Each directory must include the configuration, tokenizer assets required by that provider and weights. [Model cards and licenses](docs/THIRD_PARTY_LICENSES.md)

```sh
models="$HOME/Models"
sonook model register --id qwen3.5-9b --kind llm --provider mlx-swift-lm --path "$models/Qwen3.5-9B-4bit"
sonook model register --id qwen3-vd --kind tts --provider qwen3-tts-voice-design --path "$models/Qwen3-TTS-12Hz-1.7B-VoiceDesign-bf16"
sonook model register --id voxcpm2-8bit --kind tts --provider voxcpm2-mlx --path "$models/VoxCPM2-8bit"
sonook model register --id qwen3-asr --kind asr --provider qwen3-asr-mlx --path "$models/Qwen3-ASR-1.7B"
sonook model list
```

The Mac app can import local models in Settings. New books can use Qwen3.5 9B or Qwen4 35B-A3B for text analysis and line direction independently. A book retains both choices when resumed. Smart dubbing uses Breeze TTS 2 for voice references and expressive dialogue, and VoxCPM2 for narration and ordinary speech. Audition the cast on lines from the manuscript before recording. Finished chapters are playable while later chapters are in production. Breeze weights carry the BreezeBlue Research and Non-Commercial License. [Guided production and benchmark](docs/adr/0008-guided-book-production.md)

Pass any TXT, Markdown or EPUB file directly to `sonook`. It creates a `<title>_sonook/` folder right next to your text file (override with `--out <dir>`), automatically detects volume + chapter hierarchies, runs the local models with live five-stage progress, and exports per-chapter M4A files (grouped into ordered volume folders when volumes exist, or flat chapter files otherwise) alongside timelines, character voice cards and `verify-report.json`. Re-running the same command resumes the existing project and reuses cached analysis and audio.

```sh
sonook Tests/AudioCoreTests/Fixtures/p0-unit-sample.txt
```

You can narrow chapters, switch to `--single-file` or `--merge-volume`, choose `--format m4b` or `wav`, enforce `--strict-review`, bind a custom narrator dry-voice reference (`--narrator-ref-audio` + `--narrator-ref-text`), or keep outputs inside `~/Sonook` with `sonook build`:

```sh
book=Tests/AudioCoreTests/Fixtures/p0-unit-sample.txt
sonook "$book" --chapters 1-2 --publish
sonook "$book" --single-file --format m4b
sonook build "$book" --name "Ferry Bells" --chapters 1 --format m4b --publish
```

On completion, `sonook` prints the output folder and exported file paths. Minor ASR discrepancies, including Mandarin homophones, are recorded in `verify-report.json` for spot-checking. Add `--strict-review` to require approval for every flagged segment. In per-chapter mode, a finished build exports every ready chapter and lists any remaining blockers with recovery commands. Merged output and AudioPack publication wait for the full selection to pass review.

### Work one stage at a time

For editorial control, start a separate project. The snippets use Python 3 to read IDs from JSON. You can also copy the IDs from the CLI output.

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

If review lists a blocked line, run `sonook segment regenerate <segment-id> --project "$project"`. After listening, you can also record a decision with `sonook segment approve <segment-id> --project "$project" --note "Reviewed the reading"`. Once verification passes, export the audiobook and locate the project directory.

```sh
sonook export --project "$project" --chapters 1 --format m4a
sonook project path "$project"
```

`sonook export` writes one audio file and timeline per selected chapter, grouped by volume when available. Use `--merge-volume` or `--single-file` for merged output. An audio filename in `--out` selects single-file output unless you specify `--per-chapter` or `--merge-volume`. Add `--allow-soft-review` to include minor review findings while continuing to block hard defects.

On repeat exports, unchanged dry chapters with default author and narrator settings keep their audio files and modification times. The CLI prints `Skipped unchanged` for each reused file and includes `reused_existing: true` in its JSON report.

### Find your work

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

The database holds projects, model registrations and job state. Content-addressed assets include private production material. The project output directory holds listening copies and timelines, character cards, review reports and versioned packs. Override the root with `--workspace <dir>` or set `SONOOK_WORKSPACE`.

To remove a project and its workspace outputs, run `sonook project delete <project-id>`. Add `--keep-outputs` to retain those exports. Original manuscripts, sidecar exports and assets shared with other projects are preserved. `sonook model remove <model-id>` removes the registration and keeps the weights on disk.

## Publish locally and connect a player

For the project created above, publish its verified chapter and inspect the result. `publish` writes a directory and registers it in the local catalog. Start the server in the same workspace.

```sh
pack=$(sonook publish --project "$project" --chapters 1 --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["output_path"])')
sonook pack verify "$pack" --json
sonook releases list --project "$project"
sonook serve
```

Keep the server running. In a second terminal, check its health and create a pairing code.

```sh
curl -fsS http://127.0.0.1:8765/v1/health
sonook server pair-code --scopes catalog:read,media:download,playback:sync --json
```

The player sends the challenge ID, code and device name to `POST /v1/pair/confirm`. With the returned bearer token it can list releases, download chapter files with HTTP Range, and replay its offline progress events. Inspect pairings with `sonook server devices` and revoke one with `sonook server revoke <device-id>`. [Open format and client protocol](docs/specs/audiopack-v1.md) · [Security and private reporting](SECURITY.md)

## Project documents

[Roadmap](ROADMAP.md) · [Release notes](CHANGELOG.md) · [Contributing and tests](CONTRIBUTING.md) · [Third-party and model licenses](docs/THIRD_PARTY_LICENSES.md) · [Apache-2.0 license](LICENSE)
