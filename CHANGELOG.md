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

## [1.1.0] - 2026-12-13

### Added
- MCP host agent (optional, opt-in): `scripts/host-agent/host_agent.py` — HTTP server at `/mcp` on the Windows host, validates every request against `allowlist.json`, runs whitelisted commands only (no arbitrary shell).
- `scripts/host-agent/allowlist.json` — whitelisted commands (`host_info`, `list_dir`, `read_file`, `echo_back`) plus `stream_ping` demo with `stream: true`.
- Stream mode for long-running commands: `"stream": true` on an allowlist entry sends each stdout line as an SSE event, then a final `done` event with exit code + stderr.
- `docker/claude/mcp_bridge.py` — TCP proxy (`:8765` → `host.docker.internal:8765`) inside the compose network; required because containers cannot reach the host's `127.0.0.1` directly.
- `docker/claude/mcp_http_client.py` — MCP stdio→HTTP client inside the container; now supports `text/event-stream` (SSE) responses, forwarding each SSE `data:` line as a separate JSON-RPC response.
- `scripts/host-agent/mcp_http_client.py` — local mirror of the container client, kept in sync.
- `scripts/windows/test-mcp.ps1` / `scripts/mac/test-mcp.sh` — two-phase MCP e2e tests.
- `docs/09-mcp-host-agent.md` — architecture diagram, MCP primer, quick start, adding commands, streaming mode, safety rules, debugging.
- Architecture decision D45 (MCP host agent) in `docs/00-architecture.md`.
- Q4 KV cache quantization probe variants (`kvq4_0`, `kvq4_1`, `kvq5_0`, `kvq5_1`, `kviq4_nl`) in `tests/tuning/bench_api.py`.

### Changed
- README status: v1.0.0 → v1.1.0; added MCP host agent section with stream mode overview.
- `claude.ps1`: `.claude.json` bind-mount and `--mcp-config` are now conditional (only added when the file is present).
- Fixed latent bug in host agent where the buffered command path referenced `argv` before `build_argv()` was called.

## [1.0.1] - 2026-10-18