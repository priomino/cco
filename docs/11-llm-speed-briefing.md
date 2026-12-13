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

All measurements taken by running `tests/tuning/bench_api.py` inside the engine container, except where noted. Each variant ran once (story seed 1-2, copy trial 1-2 averaged); no variance reported yet — see methodology gaps.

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
| draft03_n3_q3_tb8 | same at -tb 8 | **4.4 story** / **8.8 copy** | 22.6 | ~3.5% faster copy than tb12 (within noise) |
| t8 | 8 threads | 5.7 | 21.3 | Same gen as base |

Key findings:

1. **Q4 KV cache (q4_0/q4_1)** is marginally slower than f16 for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool.
2. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build.
3. **ngram_simple and ngram_mod improve copy generation** to 8.5-8.7 t/s (vs 5.7 base) with ~62% acceptance — speculation helps code-rewrite workloads, not short-output file creation.
4. **ngram_map_k has 0% acceptance** — no benefit here. Looks like the mode isn't engaging rather than a weak method.
5. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s. Suggests `-t 8` may not be reaching llama-server, or the CPU is already saturated at 6 threads.
6. **Draft speculation** hurts story (base 5.35 → 4.4) but helps copy (base 5.63 → 8.5). At -tb 12: 8.5 copy; at -tb 8: 8.8 copy (~3.5%, within noise). The tb8 vs tb12 mechanism (batch-thread contention during multi-token verification) was from research memory, not verified — remove it as a claimed cause.
7. **Draft model is not earning its place.** It matches ngram_mod on copy (8.5 vs 8.7) but at 92.7% acceptance vs 62%, costs 18% on story (4.4 vs 5.35), and requires a second model file in memory. For Edit-style work, ngram_mod is the better choice. For file creation, speculation is a loss either way.
8. **Memory is misleading** — RSS at short fill undercounts a 32K allocation because untouched KV pages aren't resident. Measure peak memory (cgroup or `docker stats`) after filling the context.

---

## Superseded / retracted figures

The following numbers appeared in earlier versions of this document and must **not** be reused:

| Retracted number | Source | Correct value | Why retracted |
|-----------------|--------|---------------|---------------|
| draft03 copy at -tb 12: 32.0 t/s | "custom test" | 8.5 t/s | Different measurement path (likely counted drafted tokens) |
| draft03 copy at -tb 8: 47.6 t/s | "custom test" | 8.8 t/s | Same; exceeds theoretical ceiling (~20 t/s at 5.7 base with n-max 3) |
| draft03 story at -tb 12: 2.7 t/s | "custom test" | 4.4 t/s | Different measurement path |
| q8_0 long-fill win: 43% faster than f16 at depth 7000 | llama-bench -p 0 | N/A | Retracted; q8_0 timed out at -p 512 depth 7000 |

---

## llama-bench long-fill KV test (micro-benchmark, results)

Test: `llama-bench -m /models/Qwen3-4B-Instruct-2507-IQ4_XS.gguf -p 512 -n 128 -d 7000 -t 8 -fa on --cache-type-k <type> --cache-type-v <type>`

**f16 at depth 7000 (confirmed):**
| Metric | Value |
|--------|-------|
| Prompt t/s | 16.89 ± 0.11 |
| Generation t/s | 2.35 ± 0.16 |

**q8_0 at depth 7000: did not finish in 15 minutes (900 s timeout).** 128 tokens of generation never completed. The stated cause (dequant overhead at depth) is an inference, not a measurement. Word as "did not finish", not "not viable because of dequant". q8_0 prefill at depth may be far slower, which is consistent with the real-task result that q8_0 costs prefill time.

| KV type | Prompt t/s @ d7000 | Gen t/s @ d7000 | Notes |
|---------|-------------------|-----------------|-------|
| f16 | 16.89 | 2.35 | Confirmed |
| q8_0 | — | — | Did not finish in 15 min |

**Interpretation:** f16 prompt at depth is 16.89 t/s vs 20.3 t/s at depth 0 (from bench_api base). Prompt slows ~17% at depth. Generation drops from 5.35 base to 2.35 at depth — a 56% drop.

**Important caveats:**
- This is a pure llama-bench micro-benchmark, not through the Unsloth serving path. Results may differ from bench_api.
- At 16.89 t/s prompt, a 7,000-token prompt takes ~414 s to prefill. A 200-token reply at depth 7000 takes ~85 s on f16.
- Run q4_0 at depth too (not yet tested).
- **Do not mix K and V types** — one report saw mixed f16/q8_0 drop to ~12.7 t/s from 37.

---

## Prompt-cache reuse check — VERIFIED

Test: two consecutive requests sharing a ~1600-token prefix, differing only in the final instruction. Ran inside the container via `tmp_cache_check.py`.

| Request | Prompt tokens | Prompt t/s | Wall time |
|---------|---------------|------------|-----------|
| Request 1 (cold) | 1616 | 18.8 | 98.1s |
| Request 2 (warm, shared prefix) | 11 (new only) | 11.9 | 10.4s |

**Cache reuse works.** Request 2 evaluated only the 11 new tokens; wall time dropped ~9.4× (98.1s → 10.4s). The server log shows `cache`/`reuse` lines on request 2.

Caveats:
- Claude Code also sends side requests (title generation, summaries) that can overwrite a single cache slot. Test with those present to confirm reuse survives side traffic.
- The system prompt contains changing content (timestamps, environment info) near the top; if it diverges early, prefix matching fails. Consider `--cache-reuse N` to reuse matching chunks after the first mismatch.

---

## Engine gap: 53% (llama-bench vs bench_api) — investigation started

llama-bench depth-0 f16 gives **11.44 t/s**, but bench_api on the same engine gives **5.35 t/s** — a ~53% gap.

Finding from reading the running llama-server's cmdline (PID 1463 inside the container):

```
--parallel 1 --flash-attn on --no-context-shift -c 32768 --batch-size 2048 --ubatch-size 512
--cache-ram 2004 --fit on --jinja -tb 8 --spec-type draft-simple --spec-draft-model ... --spec-draft-n-max 3
```

Note: this server was launched by a previous session on a Qwen2.5-7B model with speculation ON and `-tb 8`. bench_api connects through Unsloth's port 8888 wrapper, which may launch its own llama-server with different flags. The `t8` variant giving exactly 5.7 t/s (same as base) suggests `-t 8` may not be reaching the server Unsloth starts.

**Next steps to close the gap:**
1. Read `/proc/<pid>/cmdline` for the llama-server that bench_api actually connects to (port 8888 wrapper), compare `-t`, `-tb`, `-fa`, `--spec-type` against llama-bench's `-t 8`.
2. Check how bench_api computes gen t/s — whether it divides tokens by wall time including prefill, vs the server's own `predicted_per_second`.
3. Launch llama-server directly (outside Unsloth) with explicit flags and hit it with the same story prompt. If ~11 t/s, the Unsloth wrapper is the regression. If ~5.4 t/s, look at model/build.

---

## What's still unverified / next steps

### Order of execution

1. **Reconcile bench_api vs llama-bench/llama-server** — PARTIALLY DONE. Draft contradictions resolved. Engine gap still open: llama-bench depth-0 = 11.44 t/s vs bench_api = 5.35 t/s (~53% gap, serving path suspected). Need to read the port-8888 wrapper's flags.
2. **Measure prompt speed at depth for each KV type** — f16 DONE (16.89 prompt / 2.35 gen t/s at d7000). q8_0 DONE but did not finish in 15 min. q4_0 not yet tested.
3. **Draft test re-runs with variance** — tb12 vs tb8 difference (~3.5%) is within run-to-run noise (story varied 2.7→4.4 across sessions). Run each variant 3+ times in alternating order and report mean/range.
4. **Prompt-cache reuse check** — DONE (9.4× speedup on shared prefix). Still need to test with Claude Code side requests present.
5. **MTP with n-max 2** — moved to bottom of list. Draft verification is compute-bound on this CPU; MTP likely yields at most 1.2-1.4× on generation and taxes prefill 10-50% on a ~74% prefill task. Run only after cache check and gap check, or skip.
6. **Qwen3-0.6B Q4 draft** — PENDING, only if cache reuse confirmed.
7. **TBQ3_0 / TBQ4_0 — skip** — PR closed by maintainer for lack of evidence.

---

## Suggested parameters for i7-1265U (tentative)

| Setting | Value | Status |
|---------|-------|--------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS | verified |
| KV / flash attn | f16 / on | verified baseline |
| Threads `-t` / `-tb` | 6 / 8 plain; 6 / 8 for speculation | `-t 8` unverified (may not reach server) |
| Batch / ubatch | 2048 / 512 | unverified |
| Context | 32K | verified |
| Speculation | ngram_mod for edits (8.7 copy t/s); draft-simple not recommended for edits (matches ngram but costs story + memory) | verified via bench_api |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. To reach 20 t/s you'd need sparse MoE (~1B active params) or successful MTP — both must pass quality gate.

---

## Methodology gaps a reviewer may flag

- **No variance reported.** Every variant ran once (2 story seeds, 2 copy trials averaged). Run each variant 3+ times in alternating order; report mean and range.
- **Confounded variables.** `kvq*` and ngram rows use `-tb 12` while `base` doesn't. The +9% prompt-speed "gains" may come from `-tb 12`, not KV type. Gen differences of 5.4 vs 5.7 are within noise.
- **Missing copy-prompt baseline.** Ngram copy results (8.5-8.7 t/s) are compared against a story baseline (5.7 t/s). Add a copy-prompt base run.
- **No quality check.** Recommending q8_0 or q4 KV needs at least KLD or perplexity at 32K context plus quality gate pass criteria. Neither appears in this document.
- **Thermals and power.** 15 W laptop part under long benchmarks; no power plan or throttling noted. Ten-minute prefills make throttling likely.
- **Unrepresentative workloads.** Story and copy aren't what Claude Code does. Add tool-call/JSON prompts; ideally replay real request logs. Published results show structured outputs benefit most from speculation.
- **Cost estimates from public benchmarks** on GPU or Apple hardware should stay labeled as hypotheses.
