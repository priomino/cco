# Step 30 - Inventory of the option surfaces (v1.1.0, phase A)

**Goal:** list the complete options of `llama-server`, `unsloth run`/`unsloth studio` and `claude`, so the parameter layers of v1.1.0 are designed from facts.

**What was done:** `scripts/windows/inventory-params.ps1` ran `--help` for each tool in throwaway containers (no network) and wrote the raw help texts to `build/params/` (git-ignored); it printed the option names and the `LLAMA_ARG_*` variable names.

**Result (as reported, exit 0):** versions: llama-server 0.6.0-dev (build 11541, newer than the 11408 of v1.0.0 because installs track the latest), Unsloth 2026.10.5, Claude Code 2.1.299.
- llama-server: 422 option names (some noise from aliases) and 147 `LLAMA_ARG_*` environment variables. Speed-related ones present: threads (`-t`, `-tb`), batch sizes (`-b`, `-ub`), KV cache types (`-ctk`, `-ctv`), `--poll`, `--prio`, CPU masks, ranges and strict mode, `--numa`, `--cache-ram`, `--ctx-checkpoints`, unified KV, and speculative decoding (`--spec-type`, several `--spec-ngram-*` variants, draft-model options `--spec-draft-*`).
- `unsloth run`: 51 options (model and quant, context, parallel slots, sampling parameters, speculative type and draft length, tool and healing switches, host, port, password, `--api-only`, and GPU or training oriented ones). No options for threads, batch sizes or cache types.
- `unsloth studio`: 26 options (adds `--models-dir`, `--ssl-certfile`, `--ssl-keyfile`).
- `claude`: 79 options, including several that need the network or the host (`--chrome`, `--cloud`, `--teleport`, `--remote-control`, `--ide`, `--desktop`) and `--exclude-dynamic-system-prompt-sections`.

**Consequence:** options llama-server has but Unsloth does not expose can only be reached through llama-server's environment variables or a wrapper; step 31 tests whether the environment variables get through.