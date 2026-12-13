# CCO v1.2 Beta - LLM Speed Boost Briefing

## Context

Project: Claude Code Offline (CCO) — a fully offline, CPU-only runner for Claude Code against a local GGUF model served by Unsloth + llama.cpp inside Docker (Windows 11 + macOS).

Reference machine: Intel Core i7-1265U, 31.4 GiB RAM, Windows 11, Rancher Desktop (moby/dockerd, 15.3 GiB Docker VM, 12 CPU), CPU profile only.

Baseline model: Qwen3-4B-Instruct-2507 IQ4_XS (~2.27 GiB), 32,768-token context.

Current generation speed target: 10 tokens/s (retargeted from 15 after tuning showed no gate-passing candidate reaches 15 t/s on this CPU).

Prompt processing: ~18-21 t/s. Generation: ~4-6 t/s (about 2 t/s after a 7,000-token prompt).

Quality gate: not yet defined in this document. Any KV quantization or speculation change needs at least KLD or perplexity at 32K context plus the project's quality gate before it can be recommended for default profiles.

---

## Verified results (cco-engine:2026.12.6-cpu, Qwen3-4B-Instruct-2507 IQ4_XS, 32K ctx)

All measurements taken by running `tests/tuning/bench_api.py` inside the engine container, except where noted.

| Variant | What it tests | Gen t/s | Prompt t/s | Notes |
|---------|---------------|---------|------------|-------|
| base | f16 KV, 6 threads, defaults | 5.7 | 21.2 | Reference |
| kvq4_0 | Q4_0 KV cache, -tb 12 | 5.5 | 23.2 | RSS 4.93 GiB (vs 6.18 f16) |
| kvq4_1 | Q4_1 KV cache, -tb 12 | 5.4 | 22.9 | RSS 4.98 GiB |
| kvq8 | Q8_0 KV cache, -tb 12 | 5.6 | 23.2 | RSS 5.36 GiB |
| kviq4_nl | IQ4_NL KV cache | 4.4 | 16.9 | Loads fine on this build |
| ngram_simple | n-gram speculation | 5.4 story / **8.5 copy** | 23.6 | 62.5% acceptance on copy |
| ngram_mod | n-gram-mod speculation | 5.4 story / **8.7 copy** | 23.9 | 61% acceptance on copy |
| ngram_map_k | n-gram-map-k speculation | 5.5 | 23.5 | **0% acceptance** — no benefit |
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **2.7 story** / **7.2 copy** | 22.6 | 92.7% acceptance copy; hurts story |
| t8 | 8 threads | 5.7 | 21.3 | Same gen as base |

Key findings:

1. **Q4 KV cache (q4_0/q4_1)** is marginally slower than f16 for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool.
2. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build.
3. **ngram_simple and ngram_mod improve copy generation** to 8.5-8.7 t/s (vs 5.7 base) with ~62% acceptance — speculation helps code-rewrite workloads, just not short-output file creation.
4. **ngram_map_k has 0% acceptance** — no benefit here. Looks like the mode isn't engaging rather than a weak method.
5. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s. Suggests `-t 8` may not be reaching llama-server, or the CPU is already saturated at 6 threads.
6. **Draft speculation hurts story (2.7 t/s at -tb 12)** — but this was measured at `-tb 12`, which is later shown to be the problematic setting for multi-token verification. Re-run at `-tb 8` before concluding.
7. **Memory is misleading** — RSS at short fill undercounts a 32K allocation because untouched KV pages aren't resident. f16 vs q8_0 differ by only 0.8 GiB RSS while the allocation difference is about 2.2 GiB. Measure peak memory (cgroup or `docker stats`) after filling the context.

---

## llama-bench long-fill KV test (micro-benchmark, not yet reconciled)

Test: `llama-bench -p 0 -n 128 -d 0,7000 -fa on -t 8`

| KV type | Depth 0 gen t/s | Depth 7000 gen t/s | Drop at long fill |
|---------|-----------------|--------------------|-------------------|
| f16 | 11.44 | 2.48 | 78% |
| q8_0 | 10.31 | **3.56** | 65% |

**q8_0 KV at depth 7000 gives 3.56 t/s vs f16's 2.48 t/s — a 43% improvement at long fill.** This contradicts public benchmarks (M5 Max, DGX Spark) where q8_0 lost at 8K-32K contexts.

**Important caveats:**
- This is a pure generation micro-benchmark (`-p 0`, no prompt). It does not count prefill.
- At 21 t/s prompt processing, a 7,000-token prompt takes ~330 s to prefill. A 200-token reply at depth 7000 takes ~80.6 s on f16 and ~56.2 s on q8_0, saving ~24 s. Unless the prefix is cached, q8_0's slower prefill likely wipes out that gain.
- The micro-benchmark shows q8_0 prompt speed *higher* than f16 (23.2 vs 21.2 t/s via bench_api), but real-task data suggests q8_0 prefill is slower. This contradiction is unexplained.
- Attention kernel appears to be the bottleneck, not DRAM bandwidth: going from depth 0 to 7000 adds ~316 ms/token on f16, implying ~3 GB/s effective bandwidth against a ~25 GB/s ceiling.
- Run `llama-bench -p 512 -n 128 -d 0,7000` to see prompt speed at depth, and test q4_0 at depth (not yet tested).
- **Do not mix K and V types** — one report saw mixed f16/q8_0 drop to ~12.7 t/s from 37.

---

## Contradictions requiring reconciliation

The following numbers cannot all be true at once and must be resolved before any recommendation:

| Claim | Source | Problem |
|-------|--------|---------|
| draft03_n3_q3 at -tb 12: 7.2 copy t/s | bench_api table above | Same config as next row but 4× slower |
| draft03 at -tb 12: 32.0 copy t/s | "custom test" | Exceeds theoretical ceiling (~20 t/s at 5.7 base with n-max 3) |
| draft03 at -tb 8: 47.6 copy t/s | "custom test" | Exceeds theoretical ceiling (~40 t/s at 11.44 base); different measurement path likely |

With n-max 3 and 92.7% acceptance, each verify step yields ~3.6 tokens. At a 5.7 t/s base, the ceiling is ~20 t/s; at 11.44 t/s (llama-bench), ~40 t/s. 47.6 exceeds even the llama-bench ceiling, so it either includes drafted tokens in the count or uses a different harness. **Do not use 47.6 in any recommendation until it is reproduced through the same bench_api harness.**

The `-tb 12 → -tb 8` mechanism (batch threads used for multi-token verification causing contention) was from research memory, not verified. Your result supports the direction but doesn't prove the cause.

---

## Engine regression — unresolved, not diagnostic-complete

The current engine (Unsloth 2026.12.6, llama.cpp b13121-mix-3cb2ae4) reports 5.7 t/s via bench_api, but llama-bench depth-0 on the same build gives 11.44 t/s. That's a ~50% gap, not 30%, and it points at the **serving path** (Unsloth load path, `n_threads=6` reported, slot/cache settings, chat template) rather than llama.cpp kernels.

- `t8` giving exactly 5.7 t/s as base suggests `-t 8` may not reach llama-server at all.
- `/llama-flags` returns 404 on this build. Read real flags from `/proc/<pid>/cmdline` or `ps` inside the container.
- CPU backend checks (`libggml-cpu-alderlake.so`, AVX2/VNNI/FMA/REPACK all enabled) cannot see the serving-path issue.
- Next step: launch the same llama.cpp binary directly with explicit flags and compare against bench_api. That comparison is more informative than another old-vs-new engine run.

---

## What's still unverified / next steps

### Order of execution

1. **Reconcile bench_api vs llama-bench/llama-server on the same engine** — the 5.7 vs 11.44 t/s gap must be explained before any regression claim.
2. **Measure prompt speed at depth for each KV type** — `llama-bench -p 512 -n 128 -d 0,7000` for f16, q8_0, and q4_0. Resolves whether q8_0 long-fill win survives prefill cost.
3. **Re-run draft test through one harness at -tb 8** — resolve the 7.2 vs 32.0 vs 47.6 contradiction. Also re-run story draft test at -tb 8.
4. **Prompt-cache reuse check** — caching alone gave 3.4× in one benchmark (Apple GPU article — label as hypothesis). Check `cache_n` and `prompt_n` in server timings on step 2 of your Claude Code loop. Claude Code also sends side requests that can evict a single cache slot.
5. **MTP with n-max 2**, then **ngram-mod,draft-mtp** on an Edit-style task — merged May 16, 2026; b13121 has it. Model: `unsloth/Qwen3.5-4B-MTP-GGUF`. No published x86 CPU numbers for dense 4B.
6. **Qwen3-0.6B Q4 draft** — only if cache reuse is confirmed.
7. **TBQ3_0 / TBQ4_0 — skip** — PR closed by maintainer for lack of evidence.

---

## Suggested parameters for i7-1265U (tentative)

| Setting | Value | Status |
|---------|-------|--------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS | verified |
| KV / flash attn | f16 / on | verified baseline |
| Threads `-t` / `-tb` | 8 / 12 plain; **8 / 8** for speculation | `-t 8` unverified (may not reach server) |
| Batch / ubatch | 2048 / 512 | unverified |
| Context | 32K | verified |
| Speculation | ngram_mod for edits at -tb 8; draft-simple at -tb 8 needs re-verification | draft numbers contradictory |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. To reach 20 t/s you'd need sparse MoE (~1B active params) or successful MTP — both must pass quality gate.

---

## Methodology gaps a reviewer may flag

- **Confounded variables.** `kvq*` and ngram rows use `-tb 12` while `base` doesn't. The +9% prompt-speed "gains" may come from `-tb 12`, not KV type. Gen differences of 5.4 vs 5.7 are within noise; no repeats reported.
- **Missing copy-prompt baseline.** Ngram copy results (8.5-8.7 t/s) are compared against a story baseline (5.7 t/s). Add a copy-prompt base run.
- **Story at -tb 12 is not evidence.** Draft hurts story was measured at `-tb 12`, the setting later shown problematic for multi-token verification. Re-run at `-tb 8`.
- **No quality check.** Recommending q8_0 or q4 KV needs at least KLD or perplexity at 32K context plus quality gate pass criteria. Neither appears in this document.
- **Thermals and power.** 15 W laptop part under long benchmarks; no power plan or throttling noted. Ten-minute prefills make throttling likely.
- **Unrepresentative workloads.** Story and copy aren't what Claude Code does. Add tool-call/JSON prompts; ideally replay real request logs. Published results show structured outputs benefit most from speculation.
- **Cost estimates from public benchmarks** on GPU or Apple hardware should stay labeled as hypotheses.
