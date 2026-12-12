# Step 32 - Environment pass-through, continued (v1.1.0, phase A)

**Goal:** find out whether `UNSLOTH_CPU_THREADS` controls the llama-server thread count, which further `LLAMA_ARG_*` variables survive, and how Unsloth's code treats the environment; print the llama-server help for the speed-related options.

**What was done:** `test-env-passthrough.ps1` v3 (scenarios `threads8` and `broad`, a static scan of Unsloth's Python code, help excerpts) in throwaway containers.

**Result (as reported, exit 0):**
- `UNSLOTH_CPU_THREADS=8` sets `OMP_NUM_THREADS=8` for Unsloth's own native pools (audio and image engines) but llama-server keeps 6 threads (half of the 12 virtual CPUs).
- Reaching the llama-server process: `LLAMA_ARG_CTX_SIZE`, `FLASH_ATTN` (both overridden by the command line: log shows 32768 and flash attention enabled), `CACHE_RAM`, `CTX_CHECKPOINTS`, `CACHE_REUSE`, `THREADS_HTTP`, `DEFRAG_THOLD` (effects not visible in the startup log). Stripped: `LLAMA_ARG_THREADS` and `LLAMA_ARG_N_PARALLEL`.
- Unsloth's code scrubs `LLAMA_ARG_SPEC_*` from the child's environment unless its own "extras" own the speculative settings, and has an extra-arguments mechanism (`llama_extra_args`, last-wins) that is not a `unsloth run` option.
- llama-server help: `--spec-type` accepts none, draft-simple, draft-eagle3, draft-mtp, draft-dflash, draft-dspark, ngram-simple, ngram-map-k, ngram-map-k4v, ngram-mod, ngram-cache (comma-separated); `--poll` 0 to 100 (default 50); `--prio` -1 to 3; `--cpu-mask`, `--cpu-range`, `--cpu-strict` have no environment variable; `--cache-ram` default 8192 MiB; KV cache types f32, f16, bf16, q8_0, q4_0, q4_1, iq4_nl, q5_0, q5_1.