# CCO v1.2 Beta - LLM Speed Boost Briefing

## Context

Project: Claude Code Offline (CCO) — a fully offline, CPU-only runner for Claude Code against a local GGUF model served by Unsloth + llama.cpp inside Docker (Windows 11 + macOS).

Reference machine: Intel Core i7-1265U, 31.4 GiB RAM, Windows 11, Rancher Desktop (moby/dockerd, 15.3 GiB Docker VM, 12 CPU), CPU profile only.

Baseline model: Qwen3-4B-Instruct-2507 IQ4_XS (~2.27 GiB), 32,768-token context.

Current generation speed target: 10 tokens/s (retargeted from 15 after tuning showed no gate-passing candidate reaches 15 t/s on this CPU).

Prompt processing: ~18-21 t/s. Generation: ~4-6 t/s (about 2 t/s after a 7,000-token prompt).

---

## Verified results (cco-engine:2026.12.6-cpu, Qwen3-4B-Instruct-2507 IQ4_XS, 32K ctx)

All measurements taken by running `tests/tuning/bench_api.py` inside the engine container.

| Variant | What it tests | Gen t/s | Prompt t/s | Notes |
|---------|---------------|---------|------------|-------|
| base | f16 KV, 6 threads, defaults | 5.7 | 21.2 | Reference |
| kvq4_0 | Q4_0 KV cache, -tb 12 | 5.5 | 23.2 | RSS 4.93 GiB (vs 6.18 f16) |
| kvq4_1 | Q4_1 KV cache, -tb 12 | 5.4 | 22.9 | RSS 4.98 GiB |
| kvq8 | Q8_0 KV cache, -tb 12 | 5.6 | 23.2 | RSS 5.36 GiB |
| kviq4_nl | IQ4_NL KV cache | 4.4 | 16.9 | Loads fine on this build (was a load failure on older build) |
| ngram_simple | n-gram speculation | 5.4 story / **8.5 copy** | 23.6 | 62.5% acceptance on copy |
| ngram_mod | n-gram-mod speculation | 5.4 story / **8.7 copy** | 23.9 | 61% acceptance on copy |
| ngram_map_k | n-gram-map-k speculation | 5.5 | 23.5 | **0% acceptance** — no benefit |
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **2.7 story** / **7.2 copy** | 22.6 | 92.7% acceptance copy; hurts story |
| draft03 (tb8) | same, but -tb 8 | **47.6 copy** | — | Custom test, 49% over tb12 |
| draft03 (tb12) | same, but -tb 12 | **32.0 copy** | — | Custom test |
| t8 | 8 threads | 5.7 | 21.3 | Same gen as base |

Key findings:

1. **Q4 KV cache (q4_0/q4_1) is marginally slower than f16** on CPU for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool.
2. **kviq4_nl does NOT fail on this engine build** — it loads fine at 4.4 t/s (slower than f16). The "-1 s" failure was on an older engine build.
3. **ngram_simple and ngram_mod improve copy generation** to 8.5-8.7 t/s (vs 5.7 base) with ~62% acceptance — speculation helps code-rewrite workloads, just not short-output file creation.
4. **ngram_map_k has 0% acceptance** — no benefit here.
5. **Draft speculation at -tb 8 gives 47.6 t/s copy vs 32.0 t/s at -tb 12** (49% improvement). This confirms the research: llama.cpp uses batch threads for multi-token decode, so verification batches at -tb 12 cause contention. **-tb 8 fixes it.**
6. **Draft speculation helps copy (7.2 t/s at tb12) but hurts story generation (2.7 t/s)** — workload-dependent.
7. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s.
8. **Memory:** q4_0 ≈ 4.9 GiB RSS vs q8_0 ≈ 5.4 GiB vs f16 ≈ 6.2 GiB at 32K.

---

## What's still unverified / next steps

### Highest priority: fix the 30% engine regression
The current engine (Unsloth 2026.12.6, llama.cpp b13121-mix-3cb2ae4) is ~30% slower across all KV types vs the old engine (2026.10.5). Before more tuning:
- Diff `/llama-flags` and the startup `system_info` line between old and new engine builds
- Confirm AVX2, FMA, AVX_VNNI and repack are enabled (i7-1265U has no AVX-512 or AMX)
- Confirm the image isn't a generic x86-64 build; compare `--fit on` behavior between builds
- Re-run both on a quiet host — contention already caused a 3× slowdown in our measurements

### MTP (not yet tested)
- Merged into llama.cpp May 16, 2026, so b13121 has it
- Invocation: `--spec-type draft-mtp --spec-draft-n-max 2` or `3`
- Needs model with MTP head: `unsloth/Qwen3.5-4B-MTP-GGUF` (not downloaded yet)
- Qwen3-4B-Instruct-2507 has no MTP head
- Qwen3.5 hybrid layers can't drop rejected tokens — checkpoint restore after each rejection is a real cost
- Optimistically ~1.5-1.7× on base of 8.4-9.5 t/s → lands near 13-15 t/s (estimate)

### Draft speculation at -tb 8 (just confirmed)
- Qwen2.5-0.5B-Q3_K_M draft at n-max 3: **47.6 t/s** at tb8 vs **32.0 t/s** at tb12 on copy workload
- Worth testing with Qwen3-0.6B draft (same family as target model)

### N-gram (just confirmed for copy workloads)
- ngram_simple: 8.5 t/s copy, ngram_mod: 8.7 t/s copy (vs 5.7 base)
- Use for Edit-heavy sessions, not file creation (short output, long prefill)

### Long-fill KV test (not covered)
- Q4/q8 KV at 7K+ token prompt — measure generation t/s after long fill. This is the only scenario where quantized KV could win on CPU.

---

## Suggested parameters for i7-1265U

| Setting | Value |
|---------|-------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS |
| KV / flash attn | f16 / on |
| Threads `-t` / `-tb` | 8 / 12 plain; **8 / 8** for speculation |
| Batch / ubatch | 2048 / 512 |
| Context | 32K |
| Speculation | draft-simple + Qwen2.5-0.5B-Q3 at -tb 8 for code; ngram_mod for edits |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. To reach 20 t/s you'd need sparse MoE (~1B active params) or successful MTP — both must pass quality gate.
