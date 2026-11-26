# Step 34 - Live inspection of the engine's API (v1.1.0, phase A)

**Goal:** read from the running engine which llama-server flags Unsloth manages, the limits of extra arguments, the slot defaults, and how `unsloth run` builds its load request.

**What was done:** `scripts/windows/inspect-unsloth-live.ps1` started the engine, ran `tests/params/inspect-unsloth-live.sh` inside the container (the API key never leaves it) and stopped the engine.

**Result (as reported, exit 0):**
- Routes: `GET /api/inference/status`, `GET /api/inference/llama-flags` (the flag catalog), `POST /api/inference/load`; authentication with the API key as a Bearer token.
- Flag catalog: 405 flags documented, 81 managed (rejected in extras): model, `--hf-*`, host, port, `--api-key*`, `--parallel`/`--n-parallel`, tools, UI, `--ssl-*`, `--mcp-*`, `--models-*`, `--slot-save-path`, `--alias`, `--pooling`, `--rerank`, `--embedding`, path, version, help. Documented and not managed (free for `llama_extra_args`): `-t/--threads`, `-tb/--threads-batch`, `--poll`, `--prio`, `--cpu-mask`, `--cpu-strict`, `--spec-type`, `--cache-ram`, `--numa`.
- Limits: `max_bytes` 32768; `default_parallel_slots` 1; `parallel_slots_clamped` false (more than one slot is possible); `probe_ok` true.
- Status: context 32768, tool support on, `cache_type_kv` unset.
- `unsloth run` forwards five load options (`gguf_variant`, `max_seq_length`, `load_in_4bit`, `tensor_parallel`, `gpu_memory_mode`) to `POST /api/inference/load` (timeout 3600 s, progress from `/load-progress`).