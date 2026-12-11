# Changelog

## Unreleased — Guided audiobook production

- Guided books can bind separate local models for cast analysis and line direction. Existing books continue with their original model, and a single selected model is shared by both stages.


- Mac Settings and `sonook model download` now offer Qwen4 MTP (`qwen4`) and Breeze TTS 2 8-bit (`breeze`) from both ModelScope and Hugging Face.
- The Mac workflow prepares a cast from the manuscript, saves the approved voices and makes each completed chapter playable. Books retain their selected models when resumed.
- Smart dubbing uses Qwen4 for direction, Breeze for voice references and expressive lines, and VoxCPM2 for narration and ordinary dialogue. Compatible VoxCPM2 requests run in batches. The Qwen4 greedy path verifies speculative tokens with the original model.
- A malformed or incomplete director response now retries the affected dialogue while retaining valid lines. A reproduction of the chapter 13 interruption completed analysis of chapters 13–15 after the fix.
- On a plugged-in M5 Max with 64 GB, ten chapters took 40 min 21 s, down from 49 min 56 s with the interruption fix alone. The first chapter was ready 38.5 s earlier. [Test conditions and results](docs/adr/0008-guided-book-production.md)
- The CLI exports chapters individually by default. Use `--single-file` for one combined export or `--merge-volume` to group by volume. Existing workspaces remain readable.

## 1.1.2 — Faster Local LLM Analysis, Accelerated VoxCPM2 TTS & Background Activity Guard

This patch release substantially accelerates both local LLM chapter analysis and local VoxCPM2 48 kHz speech synthesis on Apple Silicon while preserving synthesis accuracy, and adds macOS activity assertions so long-running inference stays at full speed in the background.

> 中文要点：本版本大幅提升本地 LLM 章节解析与 VoxCPM2 语音合成速度（在 M5 Max 20 段实测中 VoxCPM2 合成 RTF 从 0.218 降至 0.148–0.153，CER 2.38% 保持一致），并加入 macOS 活跃任务保活与显存池复用策略，消除后台降频与长文本解析冗余重试。

### Highlights & New Features
- **Accelerated local VoxCPM2 TTS inference**: Added a precision-preserving custom Metal RoPE kernel (`sonook_vox_precise_rope`) alongside `MLXFast.RoPE`, lazy post-load QKV and Gate+Up projection fusion (for both BF16 `Linear` and 8-bit `QuantizedLinear`), pre-allocated SDPA-layout KV caches with fused `.causal` attention, stateless compiled SwiGLU / CFG-Euler ops, cached reference-audio embeddings, and pipelined `asyncEval` stop checks. In 20-segment 48 kHz Release benchmarks on Apple Silicon (M5 Max), aggregate RTF improved from `0.218` to `0.148–0.153` (~32% faster) with identical 20/20 ASR CER (`2.38%`, 16/20 passed).
- **Much faster local LLM chapter analysis (`NarrativeKit` & `MLXLLMProvider`)**: Pure narration paragraphs now bypass redundant LLM attribution deterministically; dialogue attribution runs in adaptive dialogue-only windows with compact single-line JSON output; character extraction emits incremental updates for existing locked characters with strict alias hygiene (preventing alias snowballing and truncation retries); and `MLXLLMProvider` prefers text-only `LLMModelFactory` loading with real prompt/output token accounting.
- **macOS background inference activity guard (`ModelResourceManager`)**: Holds a `.userInitiated` `ProcessInfo` activity assertion across active and queued GPU model leases on macOS so local LLM/TTS/ASR synthesis is not throttled by App Nap or interrupted by idle system sleep, and reuses bounded MLX Metal caches across consecutive segments instead of flushing the pool twice per segment (still reclaiming fully on errors, evictions, and unload).

### Bug Fixes
- **Fixed character alias snowballing and speaker misattribution in long books**: Bounded aliases per character card, filtered generic honorifics from alias merging, and prevented same-chapter cross-character absorption.
- **Fixed redundant per-segment MLX Metal cache flushes**: Eliminated double `MemoryProbe.clearMLXCache()` churn between `MLXVoxCPM2Provider` and `ModelResourceManager` while preserving zero active/cached MLX memory after unload.
- **Added `ModelRuntimeTests` regression coverage**: Added unit tests verifying LongRoPE precision and weight reload invalidation, incremental KV-cache equivalence across buffer growth, sway schedule and compiled Euler math, fused projection equivalence, prefill parity, allocator reuse/error cleanup, and macOS activity assertion handoff.

### Upgrade & Compatibility
- Upgrade locally with `git pull && bash scripts/install.sh` (verify with `sonook --version`).
- Fully backward-compatible with v1.1.0 / v1.1.1 SQLite workspaces, analyzed chapters, cached segment audio, and `.audiopack` v1 releases; no migration required.

### Full Changelog
- https://github.com/KrakenP/Sonook-CLI/compare/v1.1.1...v1.1.2

## 1.1.1 — Resilient Long-Chapter Analysis, Full-Stage Resume & LAN TLS

This patch release eliminates whole-book analysis aborts caused by malformed or truncated LLM JSON on long chapters, adds full-stage project checkpoint resume to `EngineSDK`, ensures GPU model memory is always released on failure/cancellation, and enables automatic self-signed TLS for LAN sync servers.

### Highlights & New Features
- **Full-stage project resume API (`SonookEngine.resumeProjectBuild`)**: Resumes any interrupted audiobook project across chapter analysis, TTS/ASR synthesis, and export—reusing all completed chapter scripts, timbre anchors, and verified audio assets even when analysis stopped before a generation job was created.
- **Automatic workspace LAN TLS (`sonook serve --allow-lan`)**: Automatically generates and reuses an owner-only self-signed PKCS#12 TLS identity under `<workspace>/.tls/` (or loads a user-supplied `--tls-p12` / `--tls-password`), outputting the leaf certificate SHA-256 fingerprint in both `sonook serve` and `sonook server pair-code`.

### Bug Fixes
- **Fixed whole-book parsing aborting on long chapters (`NarrativeError.invalidModelJSON`)**: Added JSON formatting repair (unescaped newlines/tabs in strings and trailing commas), partial character-profile salvage from truncated outputs, two-half chunked extraction for long chapters, and graceful fallback to the existing character catalog so a single noisy chapter never aborts an entire book.
- **Fixed potential character alias merge collisions (`VoiceCatalogError.ambiguousCharacter`)**: Hardened alias sanitization and catalog merging so conflicting aliases emitted by local LLMs no longer crash chapter analysis.
- **Fixed GPU/unified memory staying resident after failed or cancelled runs**: `analyzeChapters`, `runJob`, and `resumeJob` now always unload idle models on thrown errors or cancellation instead of leaving ~4–5 GB of weights pinned in memory.
- **Readable localized narrative error descriptions**: `NarrativeError` now conforms to `LocalizedError` with clear user-facing recovery messages.

### Upgrade & Compatibility
- Upgrade locally with `git pull && bash scripts/install.sh` (verify with `sonook --version`).
- Fully backward-compatible with v1.1.0 SQLite workspaces, existing analyzed chapters, cached audio assets, and `.audiopack` v1 releases; no migration required.

### Full Changelog
- https://github.com/KrakenP/Sonook-CLI/compare/v1.1.0...v1.1.1

## 1.1.0 — Steady VoxCPM2 Narration & Upgraded One-Command Workflow

This release fixes sentence-to-sentence narrator timbre/emotion drift in VoxCPM2 synthesis and upgrades the single-command `sonook <file>` workflow for multi-volume, long-form audiobooks.

### Highlights & New Features
- **One-command `sonook <file>` with sidecar output & live progress**: Pass any TXT, Markdown, or EPUB directly to `sonook <file>` to generate per-chapter M4A audiobooks (default), timelines, character voice cards, and `verify-report.json` in `<title>_sonook/` next to the source file.
- **Volume + chapter hierarchy parsing (`contentkit_v2`)**: Automatically detects Chinese/English volume headings (e.g., `第一卷：临溪夜雨`, `卷二 xxx`, `## 第一卷`, `Volume 1`) and chapter headings (`### 第一章`, `第一章`, `Chapter 1`), creating ordered volume folders (`01_第一卷_临溪夜雨/001_第一章_南巷旧铺.m4a`) when volumes exist or flat chapter files otherwise. Use `--single-file` or `--merge-volume` for merged exports.
- **Idempotent project & cache resume**: Re-running `sonook <file>` on the same source automatically resumes the existing project, reusing already-analyzed scripts, voice anchors, and verified/audited segment audio without reloading models unnecessarily.
- **Hard vs. soft review gating**: Distinguishes genuine audio/content failures (missing/corrupted/silent/truncated/clipping/severe omission) from minor ASR homophone differences or short onomatopoeia so whole-book builds are not blocked by minor discrepancies, while still logging every item in `verify-report.json`. Pass `--strict-review` to block on any unapproved `needs_review` segment.
- **External narrator reference voice**: Supports `--narrator-ref-audio <wav> --narrator-ref-text <text>` to bind a custom studio/human voice anchor directly.
- **Resumable dual-source model downloads & workspace maintenance**: Added `sonook model download` (ModelScope / Hugging Face with resume), `sonook model remove`, and `sonook project delete`.
- **Swift SDK Reader & Voice Studio APIs**: Added project summary, reader chapter/timeline loading, safe build cancellation/resume (`resumeBuild`), voice audition previews, card updates, and selective segment rebuilds.

### Bug Fixes
- **Fixed narrator timbre, pitch, and emotion drift across sentences**: Implemented a self-contained `VoxCPM2` runner in `ModelRuntime` with official OpenBMB Ultimate Cloning (`ref_continuation` using `ref_audio_path` + `ref_text`), CFM `temperature`/`cfg_value` controls, reference edge-silence trimming, cached reference encodings, and unified `SpeechRequestBuilder` across `SpeechKit` and `WorkflowExecutors` (omitting parenthesized `control_instruction` prefixes for narrator Ultimate Cloning).
- **Fixed 9 unmapped LongRoPE weight warnings on VoxCPM2 load**: Mapped `inv_freq`, `long_factor`, and `short_factor` keys cleanly during weight sanitization.
- **Fixed volume headings being misclassified as chapters**: Volume headers are now stored strictly as metadata (`volume_number`, `volume_title`) and excluded from chapter spans so chapter numbering never shifts and trailing chapters never read the next volume title aloud.
- **Fixed LLM JSON truncation & character alias conflation**: Added expanded-budget balanced-JSON retry for truncated 9B outputs and hardened character profile prompts and alias sanitization against cross-species or paired-character conflation.

## 1.0.0 — Engine release baseline

The first stable Sonook CLI and Swift SDK bring local audio production, quality review and offline distribution into one workflow. Engine SemVer, workspace schema v5 and .audiopack format v1 have independent version numbers.

| Milestone | What shipped in the engine baseline |
|---|---|
| P0 · Native inference | Ran Chinese text analysis, speech synthesis and ASR on Apple Silicon. Measured alternate model loading, memory, reading accuracy and 48 kHz reference-locked synthesis. [Benchmarks](Benchmarks/p0-baseline.md) |
| P1 · Persistent production | Added SQLite-backed jobs, content-addressed assets, resource scheduling, cancellation and checkpoint recovery through shared services. [ADR-0002](docs/adr/0002-p1-storage-workflow-runtime.md) |
| P2 · Audiobooks | Added TXT, Markdown and EPUB import, source-linked character scripts, ASR review, per-segment retakes and chaptered M4B export. [ADR-0003](docs/adr/0003-p2-audiobook-mvp.md) |
| P3 · Long books | Added chapter memory, bounded repairs, speaker reassignment and selective cache invalidation. Verified restart after SIGKILL and a 1,500-segment workflow. [ADR-0004](docs/adr/0004-p3-long-form-reliability.md) |
| P4 · More audio formats | Added story-aware ambience and foley, explicitly authorized drama adaptation and cited private podcasts on the same production pipeline. [ADR-0005](docs/adr/0005-p4-universal-audio-and-soundscapes.md) |
| P5 · Distribution and sync | Added immutable chapter packs, scoped pairing, HTTP Range downloads, offline rewind-preserving sync, cross-edition cursor migration and spoiler-aware queries. [ADR-0006](docs/adr/0006-p5-server-distribution-and-sync.md) |
| P6 · Open-source release | Defined the 1.0.0 install/uninstall and one-command production contract, adopted Apache-2.0, documented .audiopack v1 and published bilingual setup instructions, security guidance and the dependency/model license audit in the source tree. [ADR-0007](docs/adr/0007-p6-engine-1-0-release.md) |

[English quickstart](README.md) · [中文入门](README.zh-CN.md) · [Open format](docs/specs/audiopack-v1.md)
