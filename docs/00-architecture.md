# Architecture and decisions

Decisions are recorded as they are made, with the alternatives rejected. Items marked "verify:" were not confirmed at the time of writing.

## Overview
- **Engine** (D3, D8-D12, D14, D25): a container built from `ubuntu:24.04` with Unsloth's installer in GGUF-only mode; llama.cpp (CPU) loads the model from the volume `cco_models`; started by compose with `--disable-tools`, `--parallel 1`, a 32,768-token context and a health check that means "model loaded".
- **Network** (D6, D23, D24): the compose network `cco_net` is internal (no route to the internet); no ports are published; the Claude Code container joins it on demand.
- **Claude Code** (D21, D22, D27, D28): the official native build in its own container, configured with environment files (`docker/claude/claude.env` and a mode file); three modes trade tool set against prompt size.
- **Scripts** (D24, D26, D30, D31): `claude.ps1`, `up.ps1`, `down.ps1`, install, upgrade, rollback, validation and the tests, all PowerShell, all sharing `scripts/windows/common.ps1`.
- **Future macOS support** (D7): the engine sits behind a single `engine.backend` key and a stable endpoint contract so a Docker Model Runner backend can be added later.

## D1. Everything runs in Docker
Engine, optional proxy, Claude Code and tests are containers in one compose project (`cco`). GPU mode (iGPU or CPU) is a compose profile, not a topology change.

## D2. Container runtime: Rancher Desktop with the moby (dockerd) engine
- Chosen because it was already installed, it runs dockerd in a WSL2 distro that exposes `/dev/dxg`, and a second runtime would compete for limited disk and WSL memory.
- Evidence (step 01b): a container under Rancher can see `/dev/dxg` and Intel OpenCL lists the iGPU.
- Rejected: Docker Desktop (extra install, licence terms, no demonstrated advantage here).
- Requirement stated for users: any Docker-API-compatible runtime on WSL2; tested on Rancher Desktop 1.22 in moby mode.

## D3. Engine: Unsloth (fixed)
Unsloth serves GGUF models through `llama-server` and exposes an Anthropic-compatible `/v1/messages` endpoint on the same port as the OpenAI-style endpoints (docs: https://unsloth.ai/docs/basics/api). Unsloth Studio is beta software, so versions are pinned.

## D4. API translation: native endpoint first (option A), proxy as fallback
Claude Code talks to the engine's `/v1/messages` directly. If the tool-calling conformance test fails, a `proxy` service (LiteLLM or custom) is enabled behind the same config key. Final choice is made in Phase 3 on test evidence.

## D5. GPU strategy
- Profiles `cpu` and `igpu` share image and config; only device flags and engine build variant differ.
- Unsloth's documented Intel GPU path for GGUF is Vulkan, not OpenCL (verify: selection via `UNSLOTH_LLAMA_CPP_BACKEND`). Inside WSL2 this most likely goes through Mesa `dzn` (Vulkan over D3D12) (verify:).
- `igpu` budget: two steps (Vulkan device visible in a container; engine actually offloads). If it fails, `cpu` is the default and the failure goes in troubleshooting.

## D6. Isolation from other workloads on the same engine
Other containers may already run on the user's Docker engine. Everything here uses project name `cco`, `cco-` prefixes, one network (`cco_net`), a label `com.claude-code-offline.project=cco`, no host port publishing except an optional `127.0.0.1` diagnostic port, and scripts only act on labelled resources (never `system prune`).

## D7. macOS support (scripts/mac/)

macOS scripts live in `scripts/mac/` as bash equivalents of the Windows PowerShell scripts (`install.sh`, `claude.sh`, `build-engine.sh`, `build-claude.sh`, `up.sh`, `down.sh`, `upgrade.sh`, `rollback.sh`, `uninstall.sh`, `validate-config.sh`, `wizard.sh`, plus tuning and test scripts). They share `common.sh` and `versions.sh` helpers. `claude.sh` (v4) mirrors `claude.ps1` v4: project settings `.cco.json` with approval, extra folders, environment variables, MCP bridge startup, and the same NUL-separated args file copied into the container.

The engine sits behind a single `engine.backend` config key so a Docker Model Runner backend can be added later without touching Claude Code, tests or docs structure.
## D8. The engine image is built by us, not pulled
Docker Hub lists `unsloth/unsloth` at about 7.4 GB (`core`) and about 9.95 GB (`studio`/`latest`), and those images target training. Rejected for a machine with under 20 GB free. We build from `ubuntu:24.04` with Unsloth's installer in GGUF-only mode (`UNSLOTH_NO_TORCH=1`). Studio components are AGPL-3.0; we download them at build time and do not redistribute them (relevant to the repo LICENSE choice).

## D9. `cpu` and `igpu` are two builds of one Dockerfile
Per Unsloth's docs the llama.cpp bundle (CPU or Vulkan) is chosen at install time (`UNSLOTH_FORCE_VULKAN=1`), not at launch. So a build argument selects the variant while config, ports and the proxy contract stay identical. This refines D5 (verify during the build).

## D10. Version policy: track latest, upgrade on demand (owner decision, 2026-10-06)
The original requirement was to pin Unsloth and Claude Code explicitly. The owner chose instead to track the latest releases and make upgrades easy. This supersedes the earlier "layered pinning" plan.
- Default `CCO_UNSLOTH_VERSION=latest`. An exact version can still be set in one line (optional pin). The optional installer hash check is off by default.
- `build-engine.ps1 -Upgrade` rebuilds without cache; every build is tagged with its resolved version (`cco-engine:<version>-<variant>`) so older builds remain available for rollback until deleted.
- Claude Code follows the same policy when its container is added (its self-updater to be disabled in the container so upgrades happen only on rebuild; verify the setting name then).
- Risk accepted: Unsloth is beta and a new release can break behaviour (notably tool calling). The tool-calling conformance test is the gate after every upgrade.
- Facts found in step 05: `install.sh` has no version variable and `--package` cannot carry a version, so pinning goes through a constraints file (`UV_CONSTRAINT` / `PIP_CONSTRAINT`; verify) rather than the installer.
Rejected: mandatory pinning (against the owner's preference); the official image (size, see D8).

## D11. Engine runtime layout (from image inspection, step 07)
- The engine container runs as the non-root user `cco`; the entrypoint sets `PATH` to include `/home/cco/.local/bin`.
- The server is started with `unsloth run` (alias of `unsloth studio run`), bound to `0.0.0.0` inside the compose network only; `--cloudflare` and `--secure` are never used.
- The public-IP and reachability checks (`ifconfig.me`, `check-host.net`) are disabled with Unsloth's documented switch (name to confirm in step 08).
- Unsloth also ships `unsloth start <agent>` (including Claude); we do not use it, because Claude Code runs in its own container, but the environment it sets is a useful reference.

## D12. Engine start policy (draft from step 08; confirmed on first run)
- Draft command: `unsloth run -hf <model> --context-length <N> --parallel 1 --host 0.0.0.0 --port 8888 --api-only --disable-tools --speculative-type off`.
- `--disable-tools`: server-side tools are on by default for every bind in the installed version (this contradicts a docs summary read earlier), so they are forced off. Claude Code executes its own tools on the client side.
- `--parallel 1`: each parallel slot gets context/N of the KV cache, so the default of 4 would quarter the context available to a request.
- Tool-call healing and nudging stay on (defaults). They convert text-form `<tool_call>` output of small models into structured calls; the conformance test remains the gate.
- Offline and privacy switches to set: `UNSLOTH_OFFLINE`, `UNSLOTH_LLAMA_CPP_OFFLINE`, `UNSLOTH_DISABLE_UPDATE_CHECK`, `UNSLOTH_DISABLE_STATISTICS`, plus the public-IP-check switch (name to confirm).
- Auth: the server prints an API key at start, reused per `--api-key-name`; how to supply a fixed key is open. An initial admin password is supplied through `UNSLOTH_STUDIO_PASSWORD` (generated into the git-ignored `.env`).
- Disk: the 1.6 GB uv cache is most likely hard-linked into the venv, so deleting it frees little; the hidden `.venv_t5_*` environments (non-GGUF models) are the slimming candidates, to be measured first.

## D13. Model source, storage and Claude Code environment reference (step 09)
- **Model:** `bartowski/Qwen2.5-7B-Instruct-GGUF`, file `Qwen2.5-7B-Instruct-Q4_K_M.gguf` (4.36 GiB). The `unsloth/` GGUF repo did not exist on the Hugging Face API. The download is verified against Hugging Face's published SHA-256. Model source, file and checksum are configurable (`CCO_MODEL_*`).
- **Storage:** Docker volume `cco_models`, mounted at `/models`; the download is the only step that needs the internet besides image builds.
- **Engine switches to set** (names confirmed in the installed code): `UNSLOTH_STUDIO_DISABLE_PUBLIC_CHECK=1`, `UNSLOTH_HELPER_MODEL_DISABLE=1` (stops a background pre-download of a helper model), `UNSLOTH_DISABLE_UPDATE_CHECK=1`, `UNSLOTH_DISABLE_STATISTICS=1`; `UNSLOTH_STUDIO_OFFLINE` and `UNSLOTH_OFFLINE_PROBE=0` after the model is in place (semantics to verify). To watch on slow hardware: `UNSLOTH_STUDIO_ENGINE_STALL_TIMEOUT_S`, `UNSLOTH_STUDIO_MAX_BODY_MB`.
- **API key:** `unsloth studio run` caches its key in a file `.cli_api_key_<name>_<digest>` (mode 0600) under the studio home and mints a new one only when the cached key is dead. The Claude Code container can read it from a shared volume (exact path to be confirmed on first run).
- **Claude Code environment used by Unsloth's launcher** (reference only; verify against Claude Code's documentation before use): `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_MODEL`, `CLAUDE_CODE_ATTRIBUTION_HEADER=0`, `CLAUDE_CODE_TOTAL_TOKENS_REMINDER=off`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1`, `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1`, `CLAUDE_CODE_NO_FLICKER=1`, and with a known window `CLAUDE_CODE_MAX_CONTEXT_TOKENS`, `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=90`. It also unsets provider-routing variables (`ANTHROPIC_API_KEY`, `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`, `CLAUDE_CODE_USE_FOUNDRY` and related) so nothing bypasses the local server. The attribution header and token reminder change the system-prompt prefix, which would defeat llama.cpp prompt caching (inference; to verify by measurement).

## D14. Compose layout (step 11)
- One compose file, `docker/compose.yaml`, project name `cco`, always run through the scripts (they pass `--env-file config\.env` and the profile).
- Service `engine-cpu` (profile `cpu`, container `cco-engine-cpu`, image `cco-engine:cpu`), runs as `cco` (uid 1000), network `cco_net` with alias `engine`, no published ports, model volume `cco_models` mounted read-only at `/models`.
- Command: `unsloth run -hf /models/<file> --context-length 32768 --parallel 1 --host 0.0.0.0 --port 8888 --api-only --disable-tools --speculative-type off`.
- Environment: PATH including `~/.local/bin`, `HF_HUB_DISABLE_TELEMETRY`, `UNSLOTH_STUDIO_DISABLE_PUBLIC_CHECK`, `UNSLOTH_HELPER_MODEL_DISABLE`, `UNSLOTH_DISABLE_UPDATE_CHECK`, `UNSLOTH_DISABLE_STATISTICS`, `UNSLOTH_STUDIO_PASSWORD` (from `.env`). `UNSLOTH_STUDIO_OFFLINE` and `HF_HUB_OFFLINE` are added in the offline phase, after the first run shows what they change.
- Context 32768 is the model's native maximum and about the minimum Claude Code needs; the KV cache for it is roughly 1.8 GiB (estimate; confirm from the engine log).
- Engine state: the API key is cached in `/home/cco/.unsloth/studio/auth/.cli_api_key_cli_<digest>`; that directory is created at runtime and is not in the image. Nothing is persisted yet. Persisting it (a volume on `auth/`, read-only in the Claude Code container) needs the directory added to the image and is a later step.

## D15. First measurements and readiness (step 11)
- Startup: web server up in about 11 s, model loaded in about 14 s more. Readiness must mean "model loaded" (log line `Loaded GGUF model via llama-server`), not "web server answers".
- `llama-server` is started by Unsloth with `--flash-attn on --no-context-shift --jinja --fit on` and no explicit thread count; thread tuning (`UNSLOTH_CPU_THREADS`) is a later experiment.
- Tool-call healing is part of the server; whether tool calls from this model are reliable is decided by the conformance test, not assumed.
- The engine prints the API key in its log; the compose port is not published, so the key is only usable inside the compose network.

## D16. Performance findings and the plan they imply (step 12)
- Measured on the i7-1265U under WSL2, CPU profile: prefill about 10-12 tokens/s, generation about 4 tokens/s (about 2 at 7k context), prefix cache effective. See `docs/06-known-limitations.md`.
- Earlier assumption corrected: the iGPU was expected to give only a modest gain because generation is memory-bandwidth-bound; but prefill is compute-bound and is the bottleneck for an agent, so the `igpu` attempt (two-step budget) is moved up, right after the CPU thread/power diagnostics.
- Levers, to be applied and measured one at a time: power/thermal state and thread count (step 13), iGPU via Vulkan, a smaller model, restricting Claude Code's tools to shrink its prompt, and pre-warming the prompt cache at engine start (Unsloth starts llama-server with `--slot-save-path`).

## D17. What the CPU sees inside the Docker VM (step 13)
- The VM reports the i7-1265U as 6 cores x 2 threads (12 CPUs), hiding the real hybrid layout (2 performance + 8 efficiency cores); llama.cpp therefore cannot place threads by core type, and its default thread count (not set by Unsloth) is probably 6 (to verify from the sweep).
- The llama.cpp bundle contains several CPU backends, including one for Alder Lake; which one is loaded depends on the CPU features the VM exposes (printed by the sweep).
- `llama-bench` is not available in the bundle; sweeps use `llama-server` directly.

## D18. CPU tuning outcome (step 13)
- Use at most 8 threads (6-8 are equivalent within the noise of single runs); never 12, which collapses generation speed. Unsloth does not set a thread count; `UNSLOTH_CPU_THREADS` exists and is to be tested for whether it reaches `llama-server` (not yet verified).
- Best observed CPU configuration: 8 threads, flash attention on: about 21 tokens/s prefill, 6 tokens/s generation.
- Next lever: iGPU via Vulkan (two-step budget; step 14 checks that a Vulkan device is visible).

## D19. iGPU status after attempt 1 (step 14)
- Vulkan on Ubuntu 24.04 cannot reach the Iris Xe (no `dzn`). The `igpu` profile does not work in v1.0 as it stands; `cpu` is the default.
- Remaining routes, unverified: (1) a distribution whose Mesa package includes `dzn` (Fedora or Arch are candidates), then a variant engine image on that base, subject to llama.cpp's Vulkan backend accepting a `dzn` device; (2) a locally built SYCL / Level Zero llama.cpp (Unsloth supports a local llama.cpp directory), which needs Intel's oneAPI toolchain (multi-gigabyte build stage).
- One step of the two-step iGPU budget is left; the decision on whether to spend it now is taken after step 14.

## D20. Tool-calling conformance gate (step 15)
- The test (`tests/tool-calling-conformance/conformance.py`, run by `scripts/windows/conformance.ps1`) sends requests with Claude-Code-shaped tools to `/v1/messages`: non-streaming tool call, streaming tool call with SSE event-order validation, tool-result round trip, no-tool request, multi-argument edit.
- Two levels: structure must be correct on every run; semantic correctness (right tool, right arguments) must reach 80%.
- It runs inside the engine container with the Python standard library only, so it needs nothing on the host, and it is repeated after every engine or model upgrade (see D10).
- Decision rule for a FAIL: fix the translation or template layer first (engine flags, chat template, proxy option B or C of D4); do not connect Claude Code on hope.

## D21. Claude Code runtime settings and why (step 16; from the official environment-variable reference)
- Auth and routing: `ANTHROPIC_BASE_URL` (the engine on the compose network), `ANTHROPIC_AUTH_TOKEN` (sent as a Bearer token). In the minimal mode (`CLAUDE_CODE_SIMPLE`) the documentation says authentication must come from `ANTHROPIC_API_KEY` or an `apiKeyHelper`; step 16 measures which header Claude Code really sends.
- Timeouts, because prompt processing is slow and sends no bytes before the first token: raise `API_TIMEOUT_MS`, set `API_FORCE_IDLE_TIMEOUT=0`, and raise `CLAUDE_STREAM_IDLE_TIMEOUT_MS` and `CLAUDE_BYTE_STREAM_IDLE_TIMEOUT_MS` (the latter is clamped to 10 s - 30 min); disable the non-streaming fallback (`CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK=1`) and limit retries (`CLAUDE_CODE_MAX_RETRIES`), so that a slow turn is not resent while the single-slot server is still working on it. The default idle-timeout values differ between sources, so they are set explicitly.
- Prompt size (each 1,000 tokens costs about a minute at 15-20 tokens/s): `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1`, `CLAUDE_CODE_SIMPLE_SYSTEM_PROMPT=1` (shorter system prompt, abbreviated tool descriptions) or `CLAUDE_CODE_SIMPLE=1` (minimal prompt, only Bash, file read and file edit tools, no hooks/skills/MCP/CLAUDE.md/auto memory); `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`.
- Prefix caching: `CLAUDE_CODE_ATTRIBUTION_HEADER=0` removes a block at the very start of the system prompt that a local server would treat as plain text.
- No competing background requests on the single model slot: all model aliases (`ANTHROPIC_MODEL`, `ANTHROPIC_DEFAULT_HAIKU_MODEL`, `_SONNET_`, `_OPUS_`, `CLAUDE_CODE_SUBAGENT_MODEL`) point at the one local model; `CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1`, `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false`.
- Offline and telemetry: `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` (auto-updates, telemetry, error reporting, feedback, release notes), `DISABLE_AUTOUPDATER=1`, `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1`.
- Context: `CLAUDE_CODE_MAX_CONTEXT_TOKENS=32768` (the auto-compact window variable only accepts 100,000 and up), `CLAUDE_CODE_MAX_OUTPUT_TOKENS=4096` (a larger value shrinks the usable window).
- The image is built from the official native installer and tracks the latest release (owner decision, see D10); the resolved version is recorded in `/home/cco/.cco-versions` and as a snapshot tag.

## D22. Claude Code runs in bare mode by default (step 16)
- Measured: the default Claude Code request is about 60 KB with 20 tool definitions (about 48 KB of it tools), an estimated 17,000-17,500 tokens, which is roughly 15 minutes of prompt processing at the measured 15-20 tokens/s. `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS` saves about 0.4k tokens and `CLAUDE_CODE_SIMPLE_SYSTEM_PROMPT` had no effect on an unrecognized model.
- `CLAUDE_CODE_SIMPLE=1` (bare mode) sends 3 tools (Bash, Edit, Read) and a 93-character system prompt: about 3.7 KB, roughly 1,000 tokens (about one minute). Authentication with `ANTHROPIC_AUTH_TOKEN` still produces a Bearer header, which is what the engine needs.
- Trade-off: no Write, Glob, Grep, web, subagent or task tools, and no CLAUDE.md, hooks, skills, MCP servers or auto memory in bare mode. Bash covers most of the gap. The three tools are the ones the conformance test exercised (D20).
- Full mode stays available as a configuration for faster hardware (planned key `CCO_CLAUDE_MODE=full`), but is not practical on the reference machine.
- Added for the real session: `CLAUDE_CODE_DISABLE_THINKING=1` (omit the `thinking` parameter, which Qwen2.5 does not use). Whether the engine copes with `output_config` and `metadata` is checked by the session test (step 17).

## D23. End-to-end result and what it proves (step 17)
- With `cco_net` internal, the engine starts and serves Anthropic-format requests with no internet access, and Claude Code (bare mode) completes a read-and-edit task through it. The offline claim is therefore tested at the network level (no route out), not just by configuration; a test with the host network disabled is still planned (Phase 6).
- Observed cost of a three-tool task: about 90 s, dominated by 56 s of prompt processing for the first 1,008 tokens; follow-up requests reuse the prefix cache and only process new tokens.
- Not yet covered: the interactive terminal interface, larger tasks, a bind-mounted project folder, and running everything from one `docker compose up`.

## D24. Entry point, bind mounts and key delivery (steps 18-19)
- The engine runs under compose (`up.ps1`, `down.ps1`); the Claude Code container is started on demand by `claude.ps1` with `docker create`, `docker cp` and `docker start -ai`, because its project folder is a per-invocation Windows path and it needs a terminal.
- Windows folders are bind-mounted with `--mount type=bind,source=C:\path,target=/workspace` (plain Windows notation, tested; `//c/` and `/c/` forms do not work). The container user (uid 1000) can read and write the mount.
- The engine API key is read from the running engine (`docker exec`), written to a temporary file on Windows, copied into the created container as `/tmp/cco-engine-key` and deleted from Windows immediately; the entrypoint `cco-claude-entry` exports it as `ANTHROPIC_AUTH_TOKEN` and deletes the file. The key never appears on a command line or in script output.
- Fixed Claude Code settings are in `docker/claude/claude.env`; model-dependent ones (`ANTHROPIC_MODEL` and aliases) are derived from `CCO_MODEL_FILE`. Claude Code's own configuration lives in the named volume `cco_claude_home` (`CLAUDE_CONFIG_DIR=/home/cco/.claude-cfg`).
- The engine is left running after `claude.ps1` exits (restart in seconds, about 7 GiB of memory held); `down.ps1` or `-StopEngineOnExit` stops it.

## D25. Engine health check (step 20)
- The compose service `engine-cpu` has a health check that reads the cached API key and succeeds only when `/v1/models` lists a model, i.e. the model is loaded (the web server and `/api/health` answer earlier, see D15). Interval 15 s, timeout 10 s, 8 retries, start period 90 s.
- `up.ps1` waits for `healthy` (exit 4 if the model is loaded but the check never turns healthy); `Ensure-CcoEngine` and `claude.ps1` still accept the log line `Loaded GGUF model via llama-server` as readiness, so a wrong health check cannot block a session.
- The Claude Code container is deliberately outside compose (D24), so "the stack" under `docker compose` is the engine; `claude.ps1` is the one-command entry into a session.

## D26. Engine lifecycle follows the Claude Code session (step 21)
- `claude.ps1` stops the engine when Claude Code exits (also after Ctrl+C), unless another `cco-claude-*` container is running, in which case it leaves the engine up. `-KeepEngine` keeps the engine running, which keeps the engine's prompt cache and makes the next start quick; `up.ps1` and `down.ps1` remain for manual control.
- Trade-off: stopping loses the prompt cache, so the first message of the next session needs about a minute of prompt processing again (bare mode); closing the console window abruptly cannot run the cleanup, so `down.ps1` stays the fallback.

## D27. Claude Code modes (step 22)
- `bare`: `CLAUDE_CODE_SIMPLE=1`; tools Bash, Read, Edit; about 1,000 tokens; an appended instruction tells the model to create new files with Bash (heredoc) and change files with Edit. Default.
- `lean`: normal mode with `--tools Bash,Read,Edit,Write` and git instructions off; about 3,000 tokens; an appended instruction names the Write and Edit tools.
- `full`: normal mode, all tools; about 17,000 tokens; kept for faster hardware.
- Selected with `CCO_CLAUDE_MODE` in `config/.env` or `claude.ps1 -Mode`. Common settings are in `docker/claude/claude.env`, mode settings in `docker/claude/mode-<mode>.env`.
- `CLAUDE_CODE_TOTAL_TOKENS_REMINDER=off` is set for all modes because the `<total_tokens>` line near the end of the normal-mode system prompt may change between turns and would invalidate the engine's prefix cache; its effect is checked from the llama-server prompt timings in the file-creation test.

## D28. Mode comparison (step 22)
- `bare`: about 1,060 prompt tokens, 87 s for a create-two-files task; files are written through Bash. `lean`: about 2,700 prompt tokens, 191 s; files are written with the Write tool. The cold-start cost of each session (engine freshly started) is about 1 minute for `bare` and about 2.5 minutes for `lean`.
- The default mode is the owner's choice (`CCO_CLAUDE_MODE`); `bare` stays the default until a choice is made. `full` is not practical on the reference machine.

## D29. Sampling temperature and tool-call reliability (step 24)
- Reported by the owner (interactive use): in `lean` mode the model sometimes answers with a chat message instead of a tool call. The conformance test (10/10) and the two file-creation runs did not show it, so the failure is probabilistic.
- `unsloth run --temperature` pins the sampling temperature server-side for requests that omit it (Claude Code sends none). It is exposed as `CCO_ENGINE_TEMPERATURE` (default 0.7, the model's usual default, to be confirmed against Unsloth's per-model value); 0.2 is expected to be steadier for tool use.
- `scripts/windows/test-tool-reliability.ps1` repeats the same create-and-edit task per mode and temperature and prints the answer text of every failure.

## D30. Upgrade and rollback model (step 27)
- The engine and Claude Code images track the latest releases (D10). Each build records its resolved version inside the image (`/home/cco/.cco-versions`) and leaves a snapshot tag with that version; the floating tag is what compose and the scripts use.
- `upgrade.ps1` validates the configuration, rebuilds without cache, compares versions and, if a newer version arrived, runs a gate (engine: conformance test and file-creation test; Claude Code: end-to-end entry test and file-creation test). A failed gate points the floating tag back at the previous snapshot automatically. Successful upgrades are logged in `docs/01-build-log/upgrades.md`.
- `rollback.ps1` lists snapshots and retags the floating tag to any kept version; nothing is rebuilt.
- `validate-config.ps1` checks configuration values, repository files, Docker state and the safety settings (internal network, no published ports, server-side tools disabled, `.env` git-ignored).
- Model swap stays a configuration change plus `download-model.ps1` plus the same gate tests.

## D31. Install and uninstall (step 28)
- `install.ps1` takes a machine with a running Docker engine to a working stack: prerequisite checks, `Ensure-CcoEnv` (creates `config/.env` from the example and generates `CCO_STUDIO_PASSWORD`), engine image, Claude Code image, model download with checksum verification, configuration validation, an end-to-end Claude Code session and a tool-calling conformance run; it prints a timing table. `-NoCache` rebuilds the images without Docker's layer cache.
- `Ensure-CcoEnv` is also called whenever the engine starts, so a fresh checkout does not fail on the missing password.
- `uninstall.ps1` removes only named project resources: containers `cco-*`, network `cco_net`, volumes `cco_claude_home` and `cco_workspace` (and `cco_models` with `-RemoveModel`), images `cco-engine` and `cco-claude` (all tags, so the rollback snapshots go too), and `config/.env` with `-RemoveConfig`. It never prunes, and compares the other running containers before and after.

## D32. llama.cpp parameter routes (v1.1.0, step 31)
Three routes, in this order of preference: (1) Unsloth's own options (`unsloth run ...`); (2) llama-server environment variables (`LLAMA_ARG_*`) for options that have one and that Unsloth does not strip; confirmed working: batch, micro-batch and KV cache types; confirmed stripped: threads and parallel slots; (3) a wrapper in front of `llama-server` (Unsloth reads the llama.cpp location from `UNSLOTH_LLAMA_CPP_PATH`) for everything else (options without an environment variable such as polling, priority and CPU masks, and options Unsloth strips), appending arguments after Unsloth's own (a later occurrence of a flag normally overrides an earlier one in llama.cpp; to be verified). Options that Unsloth sets on the command line (`--parallel`, `--flash-attn`, `-c`, `--fit*`, ...) cannot be changed through the environment because the command line wins.

### D32 update (step 32)
The thread count of llama-server cannot be set through the environment (`LLAMA_ARG_THREADS` is stripped) or through `UNSLOTH_CPU_THREADS` (it only sets `OMP_NUM_THREADS` for Unsloth's other engines); llama-server keeps its default of 6 threads (half of 12 virtual CPUs). Unsloth has a built-in extra-arguments mechanism (`llama_extra_args`) that is a candidate to replace the wrapper in route (3); to be confirmed in step 33.

## D33. Drive Unsloth through its API (v1.1.0 design direction, step 33)
The engine parameter layer builds a complete `LoadRequest` from configuration and posts it to `/api/inference/load` (as `unsloth run` itself does), instead of relying on command-line options or a wrapper around llama-server. Native loading parameters are fields of the request; llama.cpp options Unsloth does not expose go into `llama_extra_args`, validated by Unsloth. A reload with `force_reload` lets the tuner change parameters and models without restarting the container. Open: which flags are managed (rejected in extras) and whether the build clamps parallel slots to one; to be read from the live flag catalog (step 34).

### D33 update (step 34)
Free for `llama_extra_args` (documented and not managed): `-t`, `-tb`, `--poll`, `--prio`, `--cpu-mask`, `--cpu-strict`, `--spec-type`, `--cache-ram`, `--numa`. Managed (rejected): 81 flags covering identity, network, authentication, paths, tools, UI, model selection and `--parallel` (use the `n_parallel` field). Slots are not clamped on this build (default 1). No wrapper around llama-server is needed. Speed variants are measured through the API by `scripts/windows/tune-probe.ps1` (step 35).

## D34. Speed tuning is done through the API; every load sends explicit values (step 35)
The tuner reloads the model through `POST /api/inference/load` (8 to 10 s) and reads the applied settings back from llama-server's startup log. Unsloth keeps the previous load's `llama_extra_args` (and possibly other fields) when a load omits them, so every load sends explicit values for all fields it controls, including an empty `llama_extra_args` list, and the applied settings are checked against the expected ones. Generation speed is bound by memory bandwidth (about 6 tokens per second for the 4.36 GB model): threads, batch sizes and cache types cannot reach 10 tokens per second with this model; candidates are a smaller or sparser model and speculative decoding. Batch threads (`-tb 12`) raise prompt processing by about 15%.

## D35. Speculative decoding as the route past the memory-bandwidth wall (step 36)
Generation of normal text is limited to about 6 tokens per second by memory bandwidth with the 4.36 GB model. N-gram speculation (`--spec-type ngram-simple` or `ngram-mod`, through `llama_extra_args`, with `speculative_type` unset so the extras own the setting) raised code-rewrite generation by about 40% (6.1 to 8.4-8.8) without slowing prose. A separate draft model (`--spec-type draft-simple` with `--spec-draft-model`, a same-family model such as Qwen2.5-0.5B-Instruct, about 0.4 GB) is tested next. The benchmark of the tuner must include a realistic workload: the wall time of the standard Claude Code tasks, since copy-heavy output flatters speculation.

### D35 update (step 37)
Measured: a separate draft model (Qwen2.5-0.5B-Instruct, `draft-simple`) lowers prose generation from 6.0 to 1.4-2.3 tokens per second and gains at most about 40% on code rewriting (8.7 with 4-token drafts), no better than n-gram speculation, which costs nothing on prose. Draft models remain supported but are not recommended on this CPU. The remaining route to 10+ tokens per second is a smaller or sparser main model (generation speed is about memory bandwidth divided by the bytes read per token).

## D36. Candidate models for the tuner (step 38)
Generation speed on this CPU is bounded by memory bandwidth (about 26 GB/s) divided by the bytes read per token; the catalogue lists the bound per candidate file. A 4B-class dense model at 4-bit (about 2.1 to 2.3 GB) has a bound of 11 to 12 tokens per second; mixture-of-experts models (3 to 4B active) have bounds of 14 to 18 but need 11 to 17 GB of memory for the weights and do not fit the 15 GiB Docker VM next to the other containers. Licence policy for the catalogue: Apache-2.0 models are listed by default; models with custom terms (Gemma, Llama, the Qwen research licence) are opt-in with a visible notice. Speed counts only for candidates that pass the quality gate (tool-calling conformance and the file-creation test).

## D37. Candidate pipeline and disk policy (step 40)
`scripts/windows/tune-candidate.ps1` tests one candidate: download and checksum (`fetch-model.ps1`), speed variants through the API on the running engine (`bench_api.py`), a quality gate (tool-calling conformance and the bare file-creation test with `CCO_MODEL_FILE` in `config/.env` temporarily switched to the candidate and always restored), then deletion of the candidate file from the model volume in every case (owner's rule: tested models are not left on disk; the winner is downloaded again when adopted). Each run appends one JSON line to `build/tuning/results.jsonl`. The configured main model is never touched. Speed counts only when the gate passes; the file-creation wall time is the real-workload metric.

## D38. Memory guard (step 41)
Loading a model needs about 9 GiB of free Windows commit; below that the Windows docker client and the Docker VM can crash (step 40: free commit 6.4 GiB at the start, 0.0 GiB during the load, Docker engine gone). `Start-CcoEngine` therefore waits up to 5 minutes for at least 8 GiB of free commit and refuses to start otherwise. The candidate pipeline switches `config/.env` to the candidate before the first engine start so the main model is never loaded for a candidate test, drops the VM page cache after downloads (`Drop-CcoVmCache`), and verifies the deletion of the candidate file honestly. Structural measures (WSL `autoMemoryReclaim`, system-managed page file) are decided after reading the machine's current values.

## D39. Memory behaviour of model loads (step 43)
Candidate explanations for the commit pressure: the `none` load mode may hold the weights twice during a load (a private copy and the VM's file cache), the VM keeps cached memory after the engine stops (WSL `autoMemoryReclaim=gradual` in `.wslconfig` returns it after idle time; needs a VM restart), and about 28 GiB of Windows commit are used at idle outside per-process private bytes. `mem-report.ps1` reads the breakdown through CIM classes (the performance-counter names are localized on non-English Windows); the load-mode variants `lm_none`, `lm_mmap` and `lm_dio` of the speed probe report the VM-side memory (available memory, cache, llama-server size) and the Windows free commit before and after each load.

### D39 update (steps 42-43)
Measured: load modes (none, mmap, dio) do not change the Windows commit drop of a load in a visible way; the commit drop follows the process size, which for models with a large KV cache (Qwen3-4B: about 4.8 GB at 32K in f16) is dominated by the KV cache, so KV type and context length are tuner dimensions next to the quantisation. `.wslconfig` `autoMemoryReclaim=gradual` works (the Docker VM idles at about 1.9 GiB). Benchmarks must record the host state (CPU load, clock, power plan, AC, busiest processes); runs with many desktop applications open are not valid speed measurements.

## D40. Quiet host for speed measurements; first model near the target (step 44)
Speed measurements are only valid on a quiet host (average CPU load at most 35%, AC power, applications closed): the same candidate measured 3.5 tokens per second on a busy host and 9.6 on a quiet one. `Wait-CcoQuietHost` enforces this before each candidate (status `HOST_BUSY` otherwise), and every variant records a host snapshot. Qwen3-4B-Instruct-2507 Q4_K_M reaches 9.5 to 10.3 tokens per second on prose, 15.4 on code rewriting with `--spec-type ngram-simple`, and about 43 tokens per second of prompt processing with `-tb 12` (the 7B: 6.0, 8.8, 23.6). Its KV cache at 32K in f16 is about 4.8 GB; q8_0 and a 16K context cut the engine process from 8.5 to 5.2 GiB and raise the free Windows commit during a load from 5.8 to 9.2 GiB.

## D41. Engine profiles (step 46)
A profile (`config/profiles/<name>.json`, active copy `config/profile.json`) names the model (repository and file) and all load settings: context, parallel slots, structured Unsloth load fields (KV cache type, batch sizes, load mode) and `extra_args` for llama.cpp options Unsloth does not expose (batch threads, speculative decoding). `profile-use.ps1` downloads the model if needed and points `config/.env` at it (model file, repository, context) so that the engine starts with the right model and context; `Apply-CcoProfile` (called from `Ensure-CcoEngine` after the engine is healthy) posts a complete, explicit load request through `/api/inference/load` (one reload of 6 to 10 s); a failure leaves the engine on its defaults. `CCO_NO_PROFILE=1` disables it (the candidate pipeline sets it). `claude.ps1` passes the profile's context as `CLAUDE_CODE_MAX_CONTEXT_TOKENS`.

## D42. Settings are validated on the real task (step 46)
Micro-benchmarks nominate settings, the real task approves combinations: the profile built from individually good settings (12 batch threads, q8_0 KV cache, n-gram speculation) made the bare file-creation task 26% slower (68 s against 54 s) because the q8_0 KV cache costs prompt-processing speed (about 19% at 32K context), speculation adds overhead, and the task is dominated by prompt processing (a first request of 1,144 tokens takes 35 to 40 s of 54 s). `tune-profiles.ps1` measures the real task per profile (same model, two runs each) and records the table in `build/tuning/profiles.jsonl`. The tuner's selection must use this confirmation step and treat memory as a separate budget (f16 KV: about 8.3 GiB engine process at 32K context for the 4B model; q8_0: about 6.4).

### D42 update (step 47)
Real-task winner for Qwen3-4B-Instruct-2507 IQ4_XS: 12 batch threads with an f16 KV cache (47 s against 53 s with the defaults and 87 to 95 s for the 7B). The q8_0 KV cache and n-gram speculation are not part of the default: they cost 5 s and 1.5 s on this task and are kept as options (low memory, code-edit-heavy use). Memory is a separate budget: the default profile needs an engine process of about 8.3 GiB at 32K context; the low-memory profile `fast-4b-16k` (q8_0 KV, 16K context) about 5.2 GiB.

## D43. Claude Code parameter layer and project settings (step 49)
`claude.ps1` v4 builds the Claude Code argument list as an array (prompt, mode flags, extra folders, print-mode defaults, project arguments, command-line arguments after `--`), writes it NUL-separated to a temporary file and copies it into the created container (`/tmp/cco-claude-args`), where `cco-claude-entry` reads it and starts `claude` with exactly those tokens; no quoting layer of Windows, docker or the shell is involved. Environment variables go through a temporary env file; protected variables cannot be overridden. Project settings come from `.cco.json`; settings that reach beyond mode and volume (arguments, environment, extra folders, extra prompt text) need the user's approval, remembered by the file's SHA-256; they are ignored in non-interactive runs unless trusted explicitly. Scope A: project settings affect the Claude Code side only; the engine and the model are shared by all projects.

### D43 update (step 51)
Claude Code flags cannot follow a `--` marker when the script is started with `powershell -File` (PowerShell reads `--` as a parameter with an empty name), nor can single-dash flags be passed directly (they would match the script's own parameters). `claude.ps1` therefore takes the flags as one string (`-ClaudeArgs`, split by its own small tokenizer that honours single and double quotes and keeps backslashes literal) or as a JSON array in a file (`-ClaudeArgsFile`); the `--` marker still works in an open PowerShell session. The tokens reach Claude Code through a NUL-separated file copied into the container, so no quoting layer is involved.

### D43 update 2 (step 52)
The `--` marker does not work in an open PowerShell session either: tokens after it bind to the script's positional parameters (Prompt, Mode) before they reach `$args`. The route was removed; `claude.ps1` is an advanced script with `PositionalBinding = $false` and the project folder as its only positional parameter, so stray arguments fail with a clear PowerShell error. Claude Code's flags travel only through `-ClaudeArgs` and `-ClaudeArgsFile`.

## D44. Targets and what can reach them (step 53)
The generation target (normal text) is 20 tokens per second since 2026-12-01 (it was 10); the prompt-processing target is separate and unset (`config/tune-target.json`; `tune-report.ps1` shows the verdict). Generation reads the whole model once per token, so on this machine (about 25 GB/s) a model file of 2.27 GB has a ceiling near 11 to 12 tokens per second, which every parameter variant already reaches (10.3 to 11.2); batch threads, KV cache type and n-gram speculation change prompt processing and copy-heavy output (code edits up to 15.4 tokens per second), not ordinary generation. Higher generation targets need a model that reads less per token (sparse mixture-of-experts with about 1B active parameters), multi-token speculation (MTP, draft models), or both, and each candidate still has to pass the quality gate.

## D45. MCP host agent (optional host access) (step 55)

The MCP host agent (`scripts/host-agent/host_agent.py`) is an optional, opt-in component that breaks container isolation in a controlled way: it lets Claude Code inside the `cco-claude` container run a small, pre-approved set of commands on the Windows host.

- **Only commands listed in `scripts/host-agent/allowlist.json` can run** — no arbitrary shell. Each entry names a fixed executable + fixed argument template; callers supply only named values validated against an allow-regex.
- **`stream` flag** (default `false`): when `true`, the host agent sends each stdout line as an SSE `stdout` event, then a final `done` event with exit code + stderr. The MCP client (`docker/claude/mcp_http_client.py`) parses `text/event-stream` responses and forwards each SSE `data:` line as a separate JSON-RPC response to Claude Code.
- **Network bridge** (`docker/claude/mcp_bridge.py`): a raw TCP proxy (`:8765` → `host.docker.internal:8765`) inside the compose network. It is required because containers cannot reach the host's `127.0.0.1` directly; `cco_net` is `internal: true` (no internet) but can reach the host gateway.
- **Security**: the host agent binds to `127.0.0.1` by default. The bridge is the only network intermediary between the isolated container and the host agent. Disabled by default — nothing runs unless the user starts `host_agent.py` themselves.

See `docs/09-mcp-host-agent.md` for the full setup, how to add your own commands, streaming mode, and the safety rules.