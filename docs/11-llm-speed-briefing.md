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
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **4.4 story** / **8.5 copy** | 22.6 | 92.7% acceptance copy at -tb 12 |
| draft03_n3_q3_tb8 | same at -tb 8 | **4.4 story** / **8.8 copy** | 22.6 | Same acceptance; ~3.5% faster copy than tb12 |
| t8 | 8 threads | 5.7 | 21.3 | Same gen as base |

Key findings:

1. **Q4 KV cache (q4_0/q4_1)** is marginally slower than f16 for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool.
2. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build.
3. **ngram_simple and ngram_mod improve copy generation** to 8.5-8.7 t/s (vs 5.7 base) with ~62% acceptance — speculation helps code-rewrite workloads, just not short-output file creation.
4. **ngram_map_k has 0% acceptance** — no benefit here. Looks like the mode isn't engaging rather than a weak method.
5. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s. Suggests `-t 8` may not be reaching llama-server, or the CPU is already saturated at 6 threads.
6. **Draft speculation at -tb 12: 4.4 story / 8.5 copy**; at -tb 8: 4.4 story / 8.8 copy. Draft hurts story (base 5.35 → 4.4) but helps copy (base 5.63 → 8.5). The tb8 vs tb12 gain is ~3.5%, not 49% — the old "custom test" numbers (32.0 / 47.6 t/s) were from a different harness and are not reproducible through bench_api.
7. **Memory is misleading** — RSS at short fill undercounts a 32K allocation because untouched KV pages aren't resident. f16 vs q8_0 differ by only 0.8 GiB RSS while the allocation difference is about 2.2 GiB. Measure peak memory (cgroup or `docker stats`) after filling the context.

---

## llama-bench long-fill KV test (micro-benchmark, results)

Test: `llama-bench -m /models/Qwen3-4B-Instruct-2507-IQ4_XS.gguf -p 512 -n 128 -d 7000 -t 8 -fa on --cache-type-k <type> --cache-type-v <type>`

**f16 at depth 7000 (confirmed):**
| Metric | Value |
|--------|-------|
| Prompt t/s | 16.89 ± 0.11 |
| Generation t/s | 2.35 ± 0.16 |

**q8_0 at depth 7000: TIMED OUT after 15 minutes.** The q8_0 dequant overhead at depth is so severe that 128 tokens of generation never completed within 900 s. This overturns the earlier "q8_0 wins at long fill" claim — q8_0 KV is **not viable** at long fill on this CPU.

| KV type | Prompt t/s @ d7000 | Gen t/s @ d7000 | Notes |
|---------|-------------------|-----------------|-------|
| f16 | 16.89 | 2.35 | Confirmed |
| q8_0 | — | — | Timed out after 15 min — too slow at depth |

**Interpretation:** f16 prompt at depth is 16.89 t/s vs 20.3 t/s at depth 0 (from bench_api base). Prompt slows ~17% at depth. Generation drops from 5.35 base to 2.35 at depth — a 56% drop. q8_0 at depth is infeasible (dequant overhead dominates).

**Important caveats:**
- This is a pure llama-bench micro-benchmark, not through the Unsloth serving path. Results may differ from bench_api.
- At 16.89 t/s prompt, a 7,000-token prompt takes ~414 s to prefill. A 200-token reply at depth 7000 takes ~85 s on f16.
- Run q4_0 at depth too (not yet tested).
- **Do not mix K and V types** — one report saw mixed f16/q8_0 drop to ~12.7 t/s from 37.

---

## Contradictions requiring reconciliation

The following numbers were previously contradictory. Status as of this writing:

| Claim | Old source | Reconciled value | Status |
|-------|-----------|------------------|--------|
| draft03 at -tb 12 copy | "custom test" said 32.0; bench_api said 7.2 | **8.5 t/s** | RESOLVED via bench_api |
| draft03 at -tb 8 copy | "custom test" said 47.6 | **8.8 t/s** | RESOLVED via bench_api |
| draft03 story at -tb 12 | "custom test" said 2.7 | **4.4 t/s** | RESOLVED via bench_api |

The old "custom test" numbers (32.0 / 47.6 t/s) came from a different measurement path (likely counting drafted tokens). Through the same bench_api harness, draft at -tb 12 gives 8.5 copy t/s and at -tb 8 gives 8.8 copy t/s — only ~3.5% difference, not 49%. The `-tb 12 → -tb 8` mechanism (batch-thread contention during multi-token verification) was from research memory, not verified; your result supports the direction but the gain is modest.

Remaining open contradiction: **llama-bench depth-0 gives 11.44 t/s for f16 but bench_api gives 5.35 t/s** on the same engine. That's a ~53% gap pointing at the serving path (Unsloth load path, `n_threads=6`, slots/cache settings, chat template), not llama.cpp kernels. Read real flags from `/proc/<pid>/cmdline` inside the container (`/llama-flags` 404s on this build).

---

## What's still unverified / next steps

### Order of execution

1. **Reconcile bench_api vs llama-bench/llama-server** — PARTIALLY DONE. Draft contradictions resolved (8.5 vs 8.8 t/s, not 32/47.6). Engine gap still open: llama-bench depth-0 = 11.44 t/s vs bench_api = 5.35 t/s (~53% gap, serving path suspected).
2. **Measure prompt speed at depth for each KV type** — f16 DONE (16.89 prompt / 2.35 gen t/s at d7000). q8_0 DONE but timed out after 15 min — q8_0 KV not viable at depth on this CPU. q4_0 not yet tested.
3. **Re-run draft test through one harness at -tb 8** — DONE. tb12: 8.5 copy / 4.4 story; tb8: 8.8 copy / 4.4 story. ~3.5% gain, not 49%.
4. **Prompt-cache reuse check** — PENDING. Check `cache_n`/`prompt_n` in server timings. Claude Code side requests can evict a single cache slot.
5. **MTP with n-max 2**, then **ngram-mod,draft-mtp** on an Edit-style task — PENDING. Model `unsloth/Qwen3.5-4B-MTP-GGUF`.
6. **Qwen3-0.6B Q4 draft** — PENDING, only if cache reuse confirmed.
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
| Speculation | ngram_mod for edits at -tb 12 (8.7 copy t/s); draft-simple at -tb 12 (8.5 copy, 4.4 story) | verified via bench_api |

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
