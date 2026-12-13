# CCO v1.2 Beta - LLM Speed Boost Briefing

## Context

Project: Claude Code Offline (CCO) — a fully offline, CPU-only runner for Claude Code against a local GGUF model served by Unsloth + llama.cpp inside Docker (Windows 11 + macOS).

Reference machine: Intel Core i7-1265U, 31.4 GiB RAM, Windows 11, Rancher Desktop (moby/dockerd, 15.3 GiB Docker VM, 12 CPU), CPU profile only.

Baseline model: Qwen2.5-7B-Instruct Q4_K_M (~4.4 GiB), 32,768-token context.

Current generation speed target: 10 tokens/s (retargeted from 15 after tuning showed no gate-passing candidate reaches 15 t/s on this CPU). Best passing candidate: Qwen3-4B-Instruct-2507 IQ4_XS at 10.7 t/s.

Prompt processing: ~18-21 t/s. Generation: ~4-6 t/s (about 2 t/s after a 7,000-token prompt).

---

## What we measured (from docs/10-tuning.md and bench_api.py)

`tests/tuning/bench_api.py` loads the model through Unsloth's `/api/inference/load` API with a variant, then runs a story prompt and a code-rewrite (copy) prompt, reporting prompt-processing and generation tokens per second.

Variants tested and their measured results (from our real-task runs):

| Variant | What it tests | Measured result |
|---------|---------------|-----------------|
| `base` | f16 KV, 6 threads, defaults | Reference |
| `tb12` | 12 batch threads | Measured |
| `tb12_ub1024` | 12 batch threads + 1024 micro-batch | Measured |
| `tb12_ub256` | 12 batch threads + 256 micro-batch | Measured |
| `ngram_simple` / `ngram_map_k` / `ngram_mod` | n-gram speculation | Measured — speculation adds overhead |
| `prio2` | priority 2 | Measured |
| `kvq8` | Q8_0 KV cache | Measured — costs prompt-processing speed (~19% at 32K context) |
| `kvq4_0` | Q4_0 KV cache | Added in v1.1, measured real-task |
| `kvq4_1` | Q4_1 KV cache | Added in v1.1, measured real-task |
| `kvq5_0` | Q5_0 KV cache | Added in v1.1 |
| `kvq5_1` | Q5_1 KV cache | Added in v1.1 |
| `kviq4_nl` | IQ4_NL KV cache | Added in v1.1, failed both runs (-1 s) |
| `t8` | 8 threads | Measured — best CPU setting was 8 threads with flash attention (~21/6 t/s) |
| `lm_none` / `lm_mmap` / `lm_dio` | load mode | Measured (story only) |
| `kv8_ctx16` | Q8_0 KV + 16K context | Measured |
| `ctx16` | 16K context | Measured |
| `draft05_n4/n8/n16` | draft-simple speculation, Qwen2.5-0.5B, n-max 4/8/16 | Measured |
| `draft05_mod` | draft-simple + ngram-mod speculation | Measured |
| `draft03_n3_q3` / `draft03_n4_q3` | Qwen2.5-0.5B Q3, n-max 3/4 | Measured |

Key measured facts:

1. **Using all 12 threads collapses generation to under 1 token/s.** Best CPU setting was 8 threads with flash attention (~21 prompt / 6 generation t/s).
2. **q8_0 KV cache made the bare file-creation task 26% slower** (68 s vs 54 s) — q8_0 KV costs prompt-processing speed (~19% at 32K context), speculation adds overhead, and the task is dominated by prompt processing (a first request of 1,144 tokens takes 35-40 s of 54 s).
3. **Real-task winner for Qwen3-4B-Instruct-2507 IQ4_XS:** 12 batch threads with an f16 KV cache (47 s against 53 s with defaults, 87-95 s for 7B).
4. **Memory budget:** default profile needs ~8.3 GiB engine process at 32K context for the 4B model; low-memory profile `fast-4b-16k` (q8_0 KV, 16K context) about 5.2 GiB.
5. **kviq4_nl failed both runs (-1 s)** — IQ4_NL KV cache did not work.
6. **q4_0 real-task: 73.5 s; q4_1: 81 s — both slower than f16 baseline (50.5 s).**
7. **Fresh engine rebuild (Unsloth 2026.12.6, llama.cpp b13121-mix-3cb2ae4) is ~30% slower across all KV types vs old engine** — relative ordering preserved, f16 still default.
8. Generation reads the whole model once per token, so on ~25 GB/s memory bandwidth, a 2.27 GB model has a ceiling near 11-12 t/s — every parameter variant already reaches 10.3-11.2 t/s.

---

## What we want to know (questions for the internet-connected model)

### KV cache quantization
1. **Is Q4 KV cache quantization (q4_0, q4_1, iq4_nl) production-ready in llama.cpp/Unsloth as of late 2026?** Our measurements show q4_0 (73.5 s) and q4_1 (81 s) are both slower than f16 (50.5 s) on real tasks, and kviq4_nl failed entirely. Is this expected, or are we using it wrong?
2. **What is the correct llama.cpp invocation for Q4 KV cache?** We pass `cache_type_kv: "q4_0"` via Unsloth's `/api/inference/load` with `-tb 12` extra args. Is `cache_type_kv` the right field name? Are there additional fields needed (e.g. `cache_type_kv` vs separate KV type fields)?
3. **Does Q4 KV cache actually help on CPU?** The theory is it reduces memory bandwidth for KV cache, but our measurements show it's slower. Is there a specific model size or context length where Q4 KV wins on CPU?
4. **What is the difference between `cache_type_kv` (KV cache quant) and model weight quant (IQ4_XS)?** We understand these are different, but want confirmation of how they interact — does a Q4 KV cache with an IQ4_XS model make sense?

### N-gram speculation
5. **Is n-gram speculation (ngram-simple, ngram-map-k, ngram-mod) worthwhile on CPU for code-editing workloads?** Our measurements show it adds overhead and slows the real task. Is there a workload where it helps?
6. **What are optimal n-gram parameters (n-max, n-gram scale) for CPU-only inference?** We tested draft models Qwen2.5-0.5B with n-max 3/4/8/16; results were not compelling.

### Multi-token speculation (MTP) / draft models
7. **What is the current state of MTP (multi-token prediction) / draft model speculation in llama.cpp as of late 2026?** We tested draft-simple with Qwen2.5-0.5B draft models. Is there a better draft model choice for Qwen3-4B-Instruct?
8. **What is the optimal draft-to-target ratio?** We tested n-max 3/4/8/16; is there a formula or rule of thumb?
9. **Does MTP help CPU-only inference, or is it GPU-bound?** Our CPU measurements didn't show clear wins.

### KV cache type + context length interactions
10. **Does KV cache quantization (q4/q5/q8) become beneficial at larger context lengths (16K-32K)?** We tested `kv8_ctx16` (Q8_0 KV + 16K context). Does the memory savings of Q4 KV outweigh the compute cost at 32K context?
11. **What is the memory/performance trade-off of q4_0 vs f16 KV at 32K context?** f16 needs ~8.3 GiB at 32K; how much does q4_0 save, and at what speed cost?

### General LLM speed boosts on CPU
12. **What CPU-specific llama.cpp optimizations should we be using in late 2026?** (AVX-512, AMX, ARM NEON, etc.) Our CPU is Intel i7-1265U — are there specific compile flags or runtime flags?
13. **Is flash attention available and beneficial on CPU for this workload?** We measured 8 threads with flash attention as best (~21/6 t/s). Should flash attention always be on?
14. **What about speculative decoding with a tiny draft model (e.g. 0.5B or 1.5B)?** We tried Qwen2.5-0.5B; is there a better size or architecture?
15. **Are there llama.cpp/unSloth features released in 2026 that we're missing?** (New KV types, new speculation methods, new memory layouts, etc.)

---

## Our struggles / what failed

Please understand these are our **actual measured failures**, not theoretical concerns:

| What we tried | Result | Why it failed (our analysis) |
|---------------|--------|------------------------------|
| q8_0 KV cache + real task | 26% slower (68 s vs 54 s) | KV quant costs prompt-processing speed (~19% at 32K); task is dominated by prompt processing |
| q4_0 KV cache real task | 73.5 s vs f16 50.5 s | Q4 KV slower than f16 on CPU for this model/task |
| q4_1 KV cache real task | 81 s vs f16 50.5 s | Q4_1 KV slower than f16 |
| kviq4_nl KV cache | Failed both runs (-1 s) | IQ4_NL KV did not work at all |
| All 12 CPU threads | Generation collapses to <1 t/s | Memory bandwidth contention; 8 threads is better |
| n-gram speculation | Adds overhead, slows real task | Speculation overhead > benefit for code-editing |
| Draft model speculation (Qwen2.5-0.5B) | Not compelling | Draft model overhead > tokens saved on CPU |
| Fresh engine rebuild | ~30% slower across all KV types | Unsloth 2026.12.6 / llama.cpp b13121 is slower than previous build |

---

## Our architecture (relevant context)

- Engine: Unsloth serving GGUF models via llama-server (CPU), Anthropic-compatible `/v1/messages` endpoint
- Profiles in `config/profiles/*.json` define model + load settings (`cache_type_kv`, `n_batch`, `n_ubatch`, `extra_args` for llama.cpp)
- Real-task measurement (`tune-profiles.ps1`/`tune-profiles.sh`) runs the bare file-creation task per profile; micro-benchmarks nominate settings, real task approves them
- Generation target: 10 t/s; prompt-processing target: unset
- Model weight quant is IQ4_XS; KV cache quant is a separate runtime setting (f16 default)

---

## What we want from you

Given our measured failures above, please:

1. Confirm whether Q4 KV cache quantization is expected to help or hurt CPU-only inference for a 4B model at 32K context
2. Recommend the most promising KV cache type + speculation combination to try next
3. Point to any llama.cpp/unSloth releases in late 2026 that introduced new KV types or speculation methods we should evaluate
4. Suggest optimal parameters (threads, batch, micro-batch, context, KV type, speculation) for our i7-1265U / 31.4 GiB RAM / CPU-only setup targeting 10+ t/s generation
5. Identify which of our "failed" approaches might work with different parameters or a different model
