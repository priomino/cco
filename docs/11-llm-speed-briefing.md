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
9. **llama-bench long-fill at depth 7000:** q8_0 KV (3.56 t/s) beats f16 KV (2.48 t/s) by 43%. Quantized KV wins at long fill on CPU despite losing at short contexts.

---

## What's still unverified / next steps

### Order of execution (from fresh research)

1. ~~**Engine regression diagnostic**~~ — done; no obvious flag-level cause found, needs back-to-back engine comparison.
2. ~~**`llama-bench -d`** f16 vs q8_0 long-fill test~~ — verified: q8_0 wins at depth 7000 (3.56 vs 2.48 t/s).
3. **Prompt-cache reuse check** — caching alone gave 3.4× in one benchmark, far more than any speculation setting.
4. **MTP with n-max 2**, then **ngram-mod,draft-mtp** on an Edit-style task.
5. **Qwen3-0.6B Q4 draft** — only if cache reuse is confirmed.

### 1. Engine regression diagnostic — done
The current engine (Unsloth 2026.12.6, llama.cpp b13121-mix-3cb2ae4) is ~30% slower across all KV types vs the old engine (2026.10.5). Diagnostics run on the current engine:

- CPU backend: `libggml-cpu-alderlake.so` loaded (correct SIMD path, not generic x64)
- `system_info`: n_threads=6, n_threads_batch=6/12; AVX2=1, AVX_VNNI=1, FMA=1, REPACK=1 — all enabled
- `--fit on` works fine, memory fits
- `/llama-flags` endpoint doesn't exist in this build

No obvious cause found from flags alone. Next step: re-run both engines (2026.10.5 and 2026.12.6) back to back on a quiet host with identical flags to isolate contention from build changes.

### 2. `llama-bench -d` long-fill KV test — verified: q8_0 WINS at long fill

Contrary to the earlier research assumption, quantized KV does win at long context on CPU. Verified with `llama-bench -p 0 -n 128 -d 0,7000 -fa on -t 8`:

| KV type | Depth 0 gen t/s | Depth 7000 gen t/s | Drop at long fill |
|---------|-----------------|--------------------|-------------------|
| f16 | 11.44 | 2.48 | 78% |
| q8_0 | 10.31 | **3.56** | 65% |

**q8_0 KV at depth 7000 gives 3.56 t/s vs f16's 2.48 t/s — a 43% improvement at long fill.** This is the only scenario where quantized KV wins on CPU. The earlier public benchmarks (M5 Max, DGX Spark) showed q8_0 losing at 8K-32K, but our CPU test at depth 7000 shows the opposite: q8_0's lower memory bandwidth cost outweighs its dequant overhead once the KV cache is large enough that memory bandwidth dominates.

**Never mix K and V types** — one report saw mixed f16/q8_0 drop to ~12.7 t/s from 37.

### 3. Prompt-cache reuse check (pending)
Caching alone gave 3.4× in one benchmark — far more than any speculation setting. Check `cache_n` and `prompt_n` in the server timings on step 2 of your Claude Code loop to confirm the cache is being reused. Without cache reuse, speculation loses because the draft has to prefill the prompt too.

### 4. MTP on b13121 (not yet tested)
- Merged May 16, 2026; b13121 has it
- Invocation: `--spec-type draft-mtp --spec-draft-n-max 2` (start at 2, not 6 — n-max 2 best on iGPU sweep, gains fall off by 4 to 6)
- Model: `unsloth/Qwen3.5-4B-MTP-GGUF` is real; card lists UD-Q4_K_XL. Community requants exist (~Q4_0, ~2.6 GB — bigger than your 2.27 GB model, so bandwidth ceiling is lower ~9 t/s)
- Combine with n-gram via comma-separated: `--spec-type ngram-mod,draft-mtp`. Repeating the flag is deprecated.
- One user got 40 → 68 t/s generating, 254 t/s on a follow-up edit prompt (your Edit workload)
- Caution: prompt processing typically takes 10-50% hit with MTP, plus a slow first request. Your task is ~74% prefill. Judge on end-to-end real-task time, not gen t/s alone. Use `--no-mmproj` to skip vision (MTP memory not accounted by `--fit`).
- Rollback cost: upstream fixed recurrent-state save/restore with partial rollback before merge, so the old checkpoint-restore concern likely no longer applies as written.
- No published x86 CPU numbers for dense 4B — treat as hypothesis, real-task test decides.

### 5. Draft model Qwen3-0.6B Q4 (only if cache reuse confirmed)
- Same family instinct is right; November llama.cpp benchmark used Qwen3-8B Q4_K_M with Qwen3-0.6B Q8_0 draft: 1.72× on code, 1.65× on JSON, 1.41× on tool calls, but 0.94× on long agent steps without prompt cache. With cache, same steps ran 1.10× faster.
- Break-even acceptance near 0.43; k=4 best for mixed traffic.
- Use a **lighter draft quant than Q8_0** (Q4 roughly halves draft weight-read cost). Q8 draft is ~0.64 GB — each draft token reads draft weights too.
- Flags: `-md <draft.gguf> -ngld … --spec-draft-n-max 4 --spec-type draft-simple`. Flag names changed across builds; run `llama-server --help | grep -iE 'draft|thread'` and set draft threads to 8 only if `-td` exists for b13121.

### 6. TBQ3_0 / TBQ4_0 — skip it
PR closed by a maintainer for lack of evidence justifying the cost. PR's own CPU table has tbq4_0 generating at ~8.3 t/s vs 15.7 for f16 (~half speed). Confirm with `-ctk tbq4_0` only if you want to be thorough.

### 6. TBQ3_0 / TBQ4_0 — skip it
PR closed by a maintainer for lack of evidence justifying the cost. PR's own CPU table has tbq4_0 generating at ~8.3 t/s vs 15.7 for f16 (~half speed). Confirm with `-ctk tbq4_0` only if you want to be thorough.

---

## Suggested parameters for i7-1265U

| Setting | Value |
|---------|-------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS |
| KV / flash attn | f16 / on |
| Threads `-t` / `-tb` | 8 / 12 plain; **8 / 8** for speculation |
| Batch / ubatch | 2048 / 512 |
| Context | 32K |
| Speculation | draft-simple + Qwen2.5-0.5B-Q3 at -tb 8 for code; ngram_mod for edits; MTP + ngram-mod on Edit-style task |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. To reach 20 t/s you'd need sparse MoE (~1B active params) or successful MTP — both must pass quality gate.
