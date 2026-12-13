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

Variants tested:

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
2. **q8_0 KV cache made the bare file-creation task 26% slower** (68 s vs 54 s) — q8_0 KV costs prompt-processing speed (~19% at 32K context); the task is dominated by prompt processing (a first request of 1,144 tokens takes 35-40 s of 54 s).
3. **Real-task winner for Qwen3-4B-Instruct-2507 IQ4_XS:** 12 batch threads with an f16 KV cache (47 s against 53 s with defaults, 87-95 s for 7B).
4. **Memory budget:** default profile needs ~8.3 GiB engine process at 32K context for the 4B model; low-memory profile `fast-4b-16k` (q8_0 KV, 16K context) about 5.2 GiB.
5. **kviq4_nl failed both runs (-1 s)** — IQ4_NL KV cache did not load.
6. **q4_0 real-task: 73.5 s; q4_1: 81 s — both slower than f16 baseline (50.5 s).**
7. **Fresh engine rebuild (Unsloth 2026.12.6, llama.cpp b13121-mix-3cb2ae4) is ~30% slower across all KV types vs old engine** — relative ordering preserved, f16 still default.
8. Generation reads the whole model once per token, so on ~25 GB/s memory bandwidth, a 2.27 GB model has a ceiling near 11-12 t/s — every parameter variant already reaches 10.3-11.2 t/s.

---

## Research findings (answered by internet-connected model research)

### 1. Q4 KV cache quantization — hurts on CPU at 32K, it's a capacity tool not a speed tool

- Public benchmarks agree: quantized KV is 13-17% slower; q4_0 slightly slower than q8_0 (more unpacking/dequant per step).
- q8_0 costs under 5% at all context lengths in some sweeps; q4_0 becomes dramatically slower in prompt processing at 64K.
- Our task is **prefill-dominated** (~1.1K tokens first request), so dequant cost lands exactly where we spend time — explaining q8_0 at -19% and q4 being worse.
- **One case not yet covered:** generation t/s after a 7K-token prompt, f16 vs q8_0. By arithmetic, Qwen3-4B f16 KV is ~147 KB/token; a 7K context means ~1 GB read per generated token vs ~2.1 GB of weights. At long fill, KV reads cut generation speed — this is the only scenario where q8/q4 could win on CPU.
- Memory math: q8_0 ≈ 0.53× f16, q4_0 ≈ 0.28× f16. At 32K: q4_0 ≈ 5.1 GiB engine RSS vs 6.4 for q8_0 vs 8.3-8.5 for f16. q4_0/q4_1 runs may include a cold first run — repeat twice before ruling out.
- **Field names:** `cache_type_kv` is the right Unsloth field. Check `/api/inference/llama-flags` (or engine log) that `-ctk` and `-ctv` actually reached llama-server. For differing K/V quant (e.g. K q8_0, V q4_0), use `LLAMA_ARG_CACHE_TYPE_K/V` env vars — managed flags are rejected in extras.
- **Weights (IQ4_XS) and KV quant are independent.** Combining them is valid but quality loss compounds.
- **kviq4_nl:** a -1 s result is a load failure, not a slow run. Read the engine log for the real error. A newer proposal adds CPU-only TBQ3_0/TBQ4_0 KV types with CPU flash-attention support, benchmarked on Qwen3.5-4B — check release notes to see if merged in your build.

### 2. Speculation

**MTP is the new thing.** Merged into llama.cpp May 16, 2026, so b13121 has it. Invocation: `--spec-type draft-mtp --spec-draft-n-max 2` or `3`. Needs a model with an MTP head: candidate is `unsloth/Qwen3.5-4B-MTP-GGUF`. Qwen3-4B-Instruct-2507 has none.

Cautions:
- One report found MTP slower than baseline at every draft length on Apple Metal.
- Qwen3.5's hybrid layers can't drop rejected tokens from state, so the server restores a checkpoint after each rejection — a real cost.
- Optimistically, with 70% acceptance and n-max 2: ~1.5-1.7× on base of 8.4-9.5 t/s → lands near 13-15 t/s (estimate), not 20.

**Likely reason speculation lost:** llama.cpp uses batch thread count for any decode with more than one token. Verification batches of 2-4 tokens then run at `-tb 12`, same contention that collapses generation. **Try `-tb 8` (equal to `-t`) for every speculation test.** For a draft model, also set draft threads (`-td`) explicitly.

**Draft model:** use Qwen3-0.6B (same family as target), not Qwen2.5-0.5B. Rough formula: speedup ≈ [(1−αⁿ⁺¹)/(1−α)] / (1 + n·c), where α is per-token acceptance rate, n is n-max, c is draft cost over target cost (~0.17 for 0.6B draft). Predicts a win at α≥0.6 and n of 3-4. Our 1.4-2.3 t/s results look like a configuration problem (threads), not an inherent loss.

**N-gram:** treat as workload-specific. Micro-benchmarks showed code-rewrite generation 15.4 vs 10.3 t/s with no prose penalty on 4B models. The real-task test showed nothing because bare file creation has short output and long prefill. **Enable n-gram for Edit-heavy sessions, not file creation.** Can combine with MTP (marked experimental, aimed at non-CUDA systems). Multiple `--spec-type` flags are deprecated — use comma-separated values.

### 3. Highest priority: fix the 30% engine regression

Fix this before any further tuning — it dwarfs every parameter effect. Diff `/llama-flags` and the startup `system_info` line between old and new engines. Check for AVX2, FMA, AVX_VNNI and repack enabled. i7-1265U has no AVX-512 or AMX — don't chase those. Confirm the image isn't a generic x86-64 build; compare `--fit on` behavior between builds. Re-run both on a quiet host — contention already caused a 3× slowdown in our measurements.

### 4. Suggested parameters for i7-1265U

| Setting | Value |
|---------|-------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS |
| KV / flash attn | f16 / on (keep) |
| Threads `-t` / `-tb` | 8 / 12 for plain runs; **8 / 8** for any speculation test |
| Batch / ubatch | 2048 / 512 (1024 no gain, 256 worse) |
| Context | 32K (16K + q8_0 only when memory is tight; costs ~15%) |
| Speculation | none for creation; ngram-simple for edits; MTP on Qwen3.5-4B-MTP-GGUF as experiment |

If back to the 20 t/s target: no dense 4B will get there. Bandwidth math puts ceiling near 12 t/s. Would need sparse MoE with ~1B active parameters or successful MTP — both must pass quality gate.

### 5. Which "failures" are worth retrying

- **Worth retrying:** MTP and draft speculation at `-tb 8`/`-td` set; n-gram on edit workloads.
- **Retry for diagnosis only:** kviq4_nl (read engine log); q4 KV at long fill.
- **Don't retry:** q4_0/q4_1 KV for speed; all 12 threads for generation.

Research sources are mostly GPU or Metal benchmarks — none of the CPU MTP numbers are measured on our hardware. The tuner's real-task test should be the judge.

---

## What we want from you (follow-up questions)

Given the research above, the next steps are clear:

1. **Fix the 30% engine regression first** — diff `/llama-flags` and `system_info` between old (faster) and new (slower) engine builds; confirm AVX2/FMA/AVX_VNNI/repack, check `--fit on` behavior, re-run on quiet host.
2. **Test MTP** with `unsloth/Qwen3.5-4B-MTP-GGUF`, `--spec-type draft-mtp --spec-draft-n-max 2/3`, `-tb 8`, `-td` set, on edit-heavy workloads.
3. **Test n-gram** on Edit-heavy sessions (not file creation), possibly combined with MTP.
4. **Re-test q4/q8 KV at long fill** (7K+ token prompt, measure generation t/s) — the one case not yet covered.
5. **Diagnose kviq4_nl** by reading the engine log for the load failure.
6. Consider TBQ3_0/TBQ4_0 KV types if merged into the build (check release notes).
