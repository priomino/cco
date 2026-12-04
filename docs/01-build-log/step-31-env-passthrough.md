# Step 31 - Does the environment reach llama-server through Unsloth? (v1.1.0, phase A)

**Goal:** find out whether llama-server's `LLAMA_ARG_*` environment variables, and `UNSLOTH_CPU_THREADS`, take effect when the engine is started through `unsloth run`.

**What was done:** `scripts/windows/test-env-passthrough.ps1` started the engine image in a throwaway container on a temporary internal network three times (baseline, `LLAMA_ARG_*` set, `UNSLOTH_CPU_THREADS=6`) and read the real command line and environment of the llama-server process (`tests/params/inspect-llama.sh`) and its startup log. The first version swallowed its own diagnostics because function output was captured into the result variable; rewritten.

**Result (as reported, exit 0, Unsloth 2026.10.5, llama-server build 11541):**
- Unsloth starts llama-server with: `-m`, `--port`, `--parallel 1`, `--flash-attn on`, `--no-context-shift`, `-c 32768`, `--video-fps 1`, `--alias`, `--fit on`, `--metrics`, `--slot-save-path`, `--fit-ctx 32768`, `--jinja`, `--verbosity 4`, `--api-key-file`, `--load-mode none`. No threads, batch or cache-type flags.
- Baseline: 6 threads of 12, batch 2048, micro-batch 512, KV cache f16 1792 MiB, one slot.
- `LLAMA_ARG_BATCH=1536`, `LLAMA_ARG_UBATCH=384`, `LLAMA_ARG_CACHE_TYPE_K/V=q8_0` reached the process and took effect (KV cache 952 MiB).
- `LLAMA_ARG_THREADS=7` and `LLAMA_ARG_N_PARALLEL=3` did not reach the process (stripped by Unsloth) and the values stayed at 6 and 1.
- `UNSLOTH_CPU_THREADS=6` reached the process and `OMP_NUM_THREADS=6` was added, but 6 is the default, so its effect is unproven.