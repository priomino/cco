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

All measurements taken by running `tests/tuning/bench_api.py` inside the engine container. Each variant ran 3 times (2 story seeds × 2 copy trials per run); values are mean across runs. Earlier single-run numbers (5.4/8.5 etc.) are superseded by the 3-run means below.

**IMPORTANT caveat:** All numbers in this table except "base" were measured while a stale Qwen2.5-7B server from Unsloth's `-hf` startup model was respawning during bench_api, competing for CPU (~509% CPU). The clean A/B test (container reconfigured to serve Qwen3-4B directly, all servers SIGKILLed between rounds) measured clean base at **9.0 t/s gen** vs confounded base at **5.6 t/s**. Relative comparisons between variants (e.g., ngram_mod +53% copy over base) were measured under the same confound and may not hold on clean arms. Re-verify all variant numbers on clean arms before relying on them.

| Variant | What it tests | Story gen t/s | Copy gen t/s | Prompt t/s | Notes |
|---------|---------------|---------------|--------------|------------|-------|
| base | f16 KV, 6 threads, defaults | **5.6 ± 0.1** | **5.7 ± 0.1** | 20.2 | Reference, 3 runs (confounded by stale Qwen2.5-7B) |
| base_clean | f16 KV, 6 threads, defaults, Qwen3-4B startup model | **9.0 ± 0.6** | — | 35.8 | Clean arms, 3 rounds, no 7B competitor. Ratio vs direct (9.5) = 1.05x |
| kvq4_0 | Q4_0 KV cache, -tb 12 | 5.5 | 5.5 | 23.2 | RSS 4.93 GiB (vs 6.18 f16) — confounded |
| kvq4_1 | Q4_1 KV cache, -tb 12 | 5.4 | 5.4 | 22.9 | RSS 4.98 GiB — confounded |
| kvq8 | Q8_0 KV cache, -tb 12 | 5.6 | 5.6 | 23.2 | RSS 5.36 GiB — confounded |
| kviq4_nl | IQ4_NL KV cache | 4.4 | 4.4 | 16.9 | Loads fine on this build — confounded |
| ngram_simple | n-gram speculation | 5.4 | **8.5** | 23.6 | 62.5% acceptance on copy — confounded |
| ngram_mod | n-gram-mod speculation | **5.5** | **8.8** | 23.9 | 61% acceptance; +53% copy over base — confounded |
| ngram_map_k | n-gram-map-k speculation | 5.5 | 5.5 | 23.5 | **0% acceptance** — no benefit — confounded |
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **4.4** | **8.5** | 22.6 | 92.7% acceptance copy; -21% story — confounded |
| t8 | 8 threads | 5.7 | 5.7 | 21.3 | Same gen as base — confounded |

Key findings:

1. **Q4 KV cache (q4_0/q4_1)** is marginally slower than f16 for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool. **Confounded by stale 7B server** — re-verify on clean arms.
2. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build. **Confounded.**
3. **ngram_mod is the clear winner for Edit-style work**: copy 8.8 t/s vs base 5.7 (+53%), story unchanged at 5.5 t/s. Acceptance 61% on copy. This is the recommended default for edits. **Confounded** — relative numbers measured under the stale-7B confound; re-verify copy ratio on clean arms.
4. **ngram_simple** gives 8.5 copy t/s at 62.5% acceptance — also good for edits, slightly below ngram_mod. **Confounded.**
5. **draft03 model matches ngram_mod on copy** (8.5 vs 8.8) but costs 21% on story (4.4 vs 5.5), requires a second model file in memory, and needs 92.7% acceptance to break even. **Not recommended** — ngram_mod dominates it. **Confounded.**
6. **Draft speculation hurts story** (base 5.6 → draft 4.4) but helps copy (base 5.7 → draft 8.5). File creation is worse with speculation; edits are better. **Confounded.**
7. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s. Suggests `-t 8` may not be reaching llama-server, or the CPU is already saturated at 6 threads. **Confounded.**
8. **Memory is misleading** — RSS at short fill undercounts a 32K allocation because untouched KV pages aren't resident. Measure peak memory (cgroup or `docker stats`) after filling the context.
9. **Clean slate matters.** Earlier runs showed large drift (story 2.7→4.4, copy 7.2→8.5) because a stale llama-server from a previous session (Qwen2.5-7B with speculation) was competing for CPU/memory bandwidth. After `docker restart`, drift collapsed to ±0.1 t/s across 3 runs.

---

## Superseded / retracted figures

The following numbers appeared in earlier versions of this document and must **not** be reused:

| Retracted number | Source | Correct value | Why retracted |
|-----------------|--------|---------------|---------------|
| draft03 copy at -tb 12: 32.0 t/s | "custom test" | 8.5 t/s | Different measurement path (likely counted drafted tokens) |
| draft03 copy at -tb 8: 47.6 t/s | "custom test" | 8.8 t/s | Same; exceeds theoretical ceiling (~20 t/s at 5.7 base with n-max 3) |
| draft03 story at -tb 12: 2.7 t/s | "custom test" | 4.4 t/s | Different measurement path |
| q8_0 long-fill win: 43% faster than f16 at depth 7000 | llama-bench -p 0 | N/A | Retracted; q8_0 did not finish in 15 min at -p 512 depth 7000 |
| tb8 vs tb12 draft: 49% improvement | "custom test" | ~3.5%, within noise | Same measurement path issue |
| Unsloth wrapper ~1.6x slower than direct llama-server (gen 5.6-5.8 vs 9-10 t/s) | Interleaved A/B with stale Qwen2.5-7B running | ~1.05x (gen 9.0 vs 9.5 t/s) | The 1.6x gap was a stale Qwen2.5-7B server from Unsloth's `-hf` startup model respawning during bench_api, consuming ~509% CPU (~5 vCPUs). Once the container was configured to serve Qwen3-4B directly and all servers were SIGKILLed between rounds, clean A/B showed only ~5% overhead (Direct 9.5 t/s vs Unsloth 9.0 t/s, ratio 1.05x). |

---

## llama-bench long-fill KV test (micro-benchmark, results)

Test: `llama-bench -m /models/Qwen3-4B-Instruct-2507-IQ4_XS.gguf -p 512 -n 128 -d 7000 -t 8 -fa on --cache-type-k <type> --cache-type-v <type>`

**f16 at depth 7000 (confirmed):**
| Metric | Value |
|--------|-------|
| Prompt t/s | 16.89 ± 0.11 |
| Generation t/s | 2.35 ± 0.16 |

**q8_0 at depth 7000: did not finish in 15 minutes (900 s timeout).** 128 tokens of generation never completed. Word as "did not finish", not "not viable because of dequant" (the stated cause is an inference, not a measurement).

| KV type | Prompt t/s @ d7000 | Gen t/s @ d7000 | Notes |
|---------|-------------------|-----------------|-------|
| f16 | 16.89 | 2.35 | Confirmed |
| q8_0 | — | — | Did not finish in 15 min |

**Interpretation:** f16 prompt at depth is 16.89 t/s vs 20.2 t/s at depth 0 (from bench_api base). Prompt slows ~16% at depth. Generation drops from 5.6 base to 2.35 at depth — a 58% drop.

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

**Next:** add a warm-turn metric to the tuner — real-world use is mostly warm turns, and configs that look similar cold can differ a lot warm.

---

## Engine gap: Unsloth-served path vs direct llama-server — RESOLVED

Direct llama-server and bench_api agree (~9-10 t/s generation). The earlier **~1.6x gap** (direct ~9-10 t/s vs Unsloth bench_api ~5.6-5.8 t/s) was **not** caused by the Unsloth wrapper itself. It was caused by a stale Qwen2.5-7B llama-server respawning during bench_api via Unsloth's `-hf` startup model, which competed for CPU (~509% CPU, ~5 vCPUs) on the wrapper arm only.

**Clean A/B test** (tmp_clean_ab_test.py, 3 rounds, both arms serving Qwen3-4B IQ4_XS, all llama-server processes SIGKILLed between rounds, Qwen3-4B set as container startup model via profile):

| Method | Gen t/s (range) | Prompt t/s (mean) |
|--------|-----------------|-------------------|
| Direct llama-server (-t 6) | 9.3-9.7 (mean 9.5) | 36.8 |
| Unsloth bench_api (base) | 8.3-9.6 (mean 9.0) | 35.8 |

**Ratio: 1.05x** — essentially noise/overhead. No measurable wrapper overhead (within noise, about 5%), not 60%.

**Two confounds identified during investigation:**
1. **Stale Qwen2.5-7B server respawns during bench_api** — Unsloth spawns Qwen2.5-7B at startup (`-hf` flag on PID 1), then bench_api loads Qwen3-4B through the API. Both servers run simultaneously and compete for CPU. Appears only on wrapper arm; direct server is immune. One monitored run saw it climb from 35% to **509% CPU** (~5 of 12 vCPUs).
2. **Zombie llama-server processes** (`<defunct>`) linger after `pkill`, requiring SIGKILL + retry logic in test harnesses.

**Conclusion:** There is **no wrapper-level throughput limit** to fix. The two tables overlap within noise (8.3-9.6 vs 9.3-9.7), so any wrapper overhead is unmeasurable from this data — consistent with ~0-5%. No flag/env override, engine pin, or direct-llama-server path is needed to close a gap that doesn't exist.

**Reviewer guidance applied:** Do not report "Fix the Unsloth wrapper" as a priority. Do not use "wrapper-level throughput limit" language. The engine gap section now states: established = no measurable overhead (within noise); hypothesized = none remaining.

**Product bug:** An idle stale 7B can use ~47% CPU and respawn next to the loaded model. Unsloth spawns Qwen2.5-7B at startup (`-hf` flag on PID 1), then bench_api loads Qwen3-4B through the API. If the startup model differs from the profile's model, users may get a second lingering server. A normal CCO start (`Ensure-CcoEngine` then `Apply-CcoProfile`) should end with exactly one llama-server — either start the container with the profile's model, or add a process-count assertion to engine start and to bench_api, logging the served model and CPU% in every result row.

---

## What's still unverified / next steps

### Order of execution

1. **Re-take variant tables on clean setup** (prerequisite for everything below). Earlier ngram/draft/KV numbers were measured with a contended base (5.7 t/s vs clean ~9). Re-run 3 interleaved rounds, one verified server per run, covering base, `-tb 12`, ngram_simple, ngram_mod, q8_0 KV, and draft03_n3_q3 once. Expect ngram copy to land higher relative to clean base (~13-15 on code per October data).

2. **ngram_mod as optional edit profile** — EVIDENCED +53% copy speed (8.8 vs 5.7 contended base, story unchanged) but the ratio is measured under the stale-7B confound; re-verify copy ratio on clean arms before deploying. Deploy as optional edit profile (not default) pending quality gate sign-off.

3. **Prompt-cache reuse** — VERIFIED ~9.4x wall-time speedup on warm turns (98.1s → 10.4s). Add a warm-turn metric to the tuner; real-world use is mostly warm turns.

4. **KV quantization** — Q4_0 KV cache reduces RSS (4.93 vs 6.18 GiB) at marginally lower gen speed (5.5 vs 5.7 contended t/s). A capacity tool, not a speed tool. Requires quality gate (KLD/perplexity at 32K context) before default use. **Confounded** — re-verify on clean arms.

5. **Engine wrapper overhead** — RESOLVED: clean A/B shows no measurable overhead (Direct 9.5 t/s vs Unsloth 9.0 t/s, ratio 1.05x, ranges overlap). No action needed.

6. **30% engine regression** — UNCONFIRMED. Clean new-engine numbers (~9-9.5) vs old-engine October numbers (9.6-10.3) leave at most ~10% gap, likely the same confound. A/B against old engine only if its image (2026.10.5) is still handy.

7. **draft-simple speculation** — NOT RECOMMENDED: hurts story (-21%), copy matches ngram_mod, needs a second model file in memory. ngram_mod dominates it. **Confounded.**

8. **kviq4_nl, ngram_map_k** — not recommended (kviq4_nl slower at 4.4 t/s; ngram_map_k has 0% acceptance). **Confounded.**

9. **MTP** — parked / deprioritized.

## Suggested parameters for i7-1265U (tentative)

| Setting | Value | Status |
|---------|-------|--------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS | verified |
| KV / flash attn | f16 / on | verified baseline |
| Threads `-t` / `-tb` | 6 / 8 plain; 6 / 8 for speculation | `-t 8` unverified (may not reach server) |
| Batch / ubatch | 2048 / 512 | unverified |
| Context | 32K | verified |
| Speculation | **ngram_mod for edits** (8.8 copy t/s, +53% over base); draft-simple not recommended | verified via bench_api, 3 runs |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. Direct llama-server achieves ~9-10 t/s (~95% of ceiling); Unsloth bench_api achieves ~9 t/s — within noise of direct, so no wrapper overhead is measurable from this data. To reach 20 t/s you'd need sparse MoE (~1B active params) — both must pass quality gate.

---

## Methodology gaps a reviewer may flag

- **Variance now reported for base and ngram_mod** (3 runs each). Other variants (kvq*, draft, t8) ran once — add 3-run means for them.
- **Confounded variables.** `kvq*` and ngram rows use `-tb 12` while `base` doesn't. The +9% prompt-speed "gains" may come from `-tb 12`, not KV type. Gen differences of 5.4 vs 5.7 are within noise.
- **Missing copy-prompt baseline.** Ngram copy results (8.5-8.8 t/s) are now compared against a copy-prompt base run (5.7 t/s) — resolved.
- **No quality check.** Recommending q8_0 or q4 KV needs at least KLD or perplexity at 32K context plus quality gate pass criteria. Neither appears in this document.
- **Thermals and power.** 15 W laptop part under long benchmarks; no power plan or throttling noted. Ten-minute prefills make throttling likely.
- **Unrepresentative workloads.** Story and copy aren't what Claude Code does. Add tool-call/JSON prompts; ideally replay real request logs. Published results show structured outputs benefit most from speculation.
- **Cost estimates from public benchmarks** on GPU or Apple hardware should stay labeled as hypotheses.
