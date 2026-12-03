# Changelog

## [1.0.1] - 2026-10-18
- Fixed: gitattributes now forces LF line endings, so a clone on Windows no longer breaks docker/claude/entrypoint.sh.
- Fixed: the request-size stub test no longer uses a key-shaped dummy token (release check false positive).

## [1.0.0] - 2026-10-14

First release. Windows 11, CPU only.

### Added
- Engine container (Unsloth, GGUF-only, prebuilt llama.cpp for CPU) built by `build-engine.ps1`; model Qwen2.5-7B-Instruct Q4_K_M downloaded into the volume `cco_models` and verified by SHA-256 (`download-model.ps1`).
- Compose stack with an internal network (no route to the internet), no published ports, server-side tools disabled and a health check that means "model loaded".
- Claude Code container built from the official native installer, configured for offline use (telemetry, updates and non-essential traffic off; timeouts raised for slow prompt processing); modes `bare` (default), `lean` and `full`.
- One-command entry point `claude.ps1` with `up.ps1` and `down.ps1`: bind-mounted Windows project folders, the engine key passed without appearing on a command line, the engine stopping with the session.
- Tests: tool-calling conformance (structure and semantics, streaming included), file creation, tool-call reliability, end to end, up/down acceptance, offline verification.
- `install.ps1`, `uninstall.ps1`, `validate-config.ps1`, `upgrade.ps1` (gate tests and automatic rollback) and `rollback.ps1`; automatic generation of the engine password.
- Documentation: architecture decisions D1 to D31 with rejected alternatives, a step-by-step build log, troubleshooting from the problems actually met, known limitations with measured numbers, and a roadmap.

### Not included
- GPU acceleration (no usable Vulkan driver for the integrated GPU in the container), macOS and Linux hosts, access to the engine from the host, parallel Claude Code sessions. See `docs/07-roadmap.md`.

## v1.1.0 (in progress)
- Parameter inventory of llama-server, Unsloth and Claude Code (build log step 30); environment pass-through experiment (step 31).
- Unsloth extra-arguments mechanism found by source scan (build log step 32); load schema inspection (step 33).
- Unsloth LoadRequest schema inspected; design direction: drive the engine through its API (build log step 33, architecture D33).
- Live flag catalog read from the engine; API-driven speed probe (build log steps 34 and 35).
- API speed probe with explicit resets and a copy benchmark (build log steps 35 and 36).
- `fetch-model.ps1` (general GGUF downloader with checksum verification); draft-model speculation variants in the speed probe (build log steps 36 and 37).
- Draft-model speculation measured (slower on this CPU); candidate-model catalogue probe `catalog-probe.ps1` and `config/catalog-seed.txt` (build log steps 37 and 38).
- Candidate model catalogue with licences, sizes and speed ceilings; second seed list (build log steps 38 and 39).
- Candidate pipeline `tune-candidate.ps1` (download, API speed test, quality gate, delete); results in `build/tuning/results.jsonl` (build log steps 39 and 40).
- Memory guard before engine starts, VM cache helper, candidate pipeline v2 with honest deletion check (build log steps 40 and 41).
- `mem-report.ps1`, load-mode variants and memory lines in the speed probe, `.wslconfig` reclaim setting (build log steps 40 and 43).
- Host snapshot next to every speed measurement, KV and context variants, first complete candidate run (build log steps 43 and 44).
- Quiet-host guard, `tune-queue.ps1` and `tune-report.ps1` (build log steps 44 and 45).
- Engine profiles: `profile-use.ps1`, automatic application after the engine starts, `test-profile.ps1`; candidate queue results (build log steps 45 and 46).
- `tune-profiles.ps1`: real-task measurement per engine profile (build log steps 46 and 47).
- Shipped profiles rewritten from real-task measurements: `fast-4b-32k` (12 batch threads), `fast-4b-16k` (low memory) (build log steps 47 and 48).
- `claude.ps1` v4: any Claude Code flag after `--`, extra folders, environment variables, `-DryRun`, project settings `.cco.json` with approval (build log step 49, architecture D43).
- `config/tune-target.json` (generation target 20 tokens/s), `tune-report.ps1` v2 with the verdict, `probe-sparse.ps1` (build log step 53, architecture D44).