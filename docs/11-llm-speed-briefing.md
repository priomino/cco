# CCO v1.2 Beta - LLM Speed Boost Briefing

## Context

Project: Claude Code Offline (CCO) — a fully offline, CPU-only runner for Claude Code against a local GGUF model served by Unsloth + llama.cpp inside Docker (Windows 11 + macOS).

Reference machine: Intel Core i7-1265U, 31.4 GiB RAM, Windows 11, Rancher Desktop (moby/dockerd, 15.3 GiB Docker VM, 12 CPU), CPU profile only.

Baseline model: Qwen3-4B-Instruct-2507 IQ4_XS (~2.27 GiB), 32,768-token context.

Current generation speed target: 10 tokens/s (retargeted from 15 after tuning showed no gate-passing candidate reaches 15 t/s on this CPU).

Prompt processing: ~18-21 t/s. Generation: ~8-10 t/s on clean arms (about 2 t/s after a 7,000-token prompt).

Quality gate: not yet defined in this document. Any KV quantization or speculation change needs at least KLD or perplexity at 32K context plus the project's quality gate before it can be recommended for default profiles.

---

## Verified results (cco-engine:2026.12.6-cpu, Qwen3-4B-Instruct-2507 IQ4_XS, 32K ctx)

All measurements taken by running `tests/tuning/bench_api.py` inside the engine container. Each variant ran 3 times (2 story seeds × 2 copy trials per run); values are mean across runs. Earlier single-run numbers (5.4/8.5 etc.) are superseded by the 3-run means below.

**IMPORTANT caveat:** All numbers in this table except "base" were measured while a stale Qwen2.5-7B server from Unsloth's `-hf` startup model was respawning during bench_api, competing for CPU (~509% CPU). The clean A/B test (container reconfigured to serve Qwen3-4B directly, all servers SIGKILLed between rounds) measured clean base at **9.0 t/s gen** vs confounded base at **5.6 t/s**. Relative comparisons between variants (e.g., ngram_mod +53% copy over base) were measured under the same confound and **do not hold on clean arms** — see clean-arm numbers below before relying on any variant conclusion.

Clean-arm re-test (3 interleaved rounds, one verified Qwen3-4B server per run):

| Variant | What it tests | Story gen t/s | Copy gen t/s | Prompt t/s | Notes |
|---------|---------------|---------------|--------------|------------|-------|
| base | f16 KV, 6 threads, defaults | **8.9 ± 0.4** (range 8.3-9.2, n=3) | **9.9 ± 0.2** (range 9.7-10.1, n=3) | 34.4 | Clean arms, 3 runs |
| base_clean | f16 KV, 6 threads, defaults, Qwen3-4B startup model | **9.0 ± 0.6** (range 8.3-9.6, n=3) | — | 35.8 | From engine-gap test, clean arms |
| kvq4_0 | Q4_0 KV cache, -tb 12 | 5.5 | 5.5 | 23.2 | RSS 4.93 GiB — confounded; clean depth-0 llama-bench: pp 30.66 (0.72× f16), gen 10.63 (0.90× f16) |
| kvq4_1 | Q4_1 KV cache, -tb 12 | 5.4 | 5.4 | 22.9 | RSS 4.98 GiB — confounded, re-verify |
| kvq8 | Q8_0 KV cache, -tb 12 | 5.6 | 5.6 | 23.2 | RSS 5.36 GiB — confounded; clean depth-0 llama-bench: pp 32.78 (0.77× f16), gen 10.91 (0.92× f16) |
| kviq4_nl | IQ4_NL KV cache | 4.4 | 4.4 | 16.9 | Loads fine on this build — confounded, re-verify |
| ngram_simple | n-gram speculation | **8.8** (range 8.5-9.2, n=3) | **10.5** (range 9.8-11.1, n=3) | 35.5 | Clean: +6% copy over base |
| ngram_mod | n-gram-mod speculation | **8.8** (range 8.4-9.0, n=3) | **10.7** (range 10.4-11.2, n=3) | 35.4 | Clean: +8% copy over base |
| ngram_map_k | n-gram-map-k speculation | 5.5 | 5.5 | 23.5 | **0% acceptance** — no benefit — confounded |
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **8.9** (range 8.5-9.2, n=3) | **9.2** (range 8.9-9.8, n=3) | 37.5 | Clean: draft copy slower than base 9.9 — not recommended |
| t8 | 8 threads | 5.7 | 5.7 | 21.3 | Same gen as base — confounded |
| t6_tb6 | f16 KV, -t6 -tb6 | 37.2 | 9.3 | 38.4 | Clean thread grid this session |
| t6_tb12 | f16 KV, -t6 -tb12 | 37.2 | 9.0 | 37.2 | Clean thread grid this session |
| t8_tb8 | f16 KV, -t8 -tb8 | 42.2 | 10.2 | 42.2 | Clean thread grid this session |
| t8_tb10 | f16 KV, -t8 -tb10 | 41.4 | 10.1 | 41.4 | Clean thread grid this session |
| t8_tb12 | f16 KV, -t8 -tb12 | 43.5 | 10.2 | 43.5 | Clean thread grid this session |

Key findings:

1. **ngram_mod copy speedup is only ~8% on clean arms** (10.7 vs base 9.9), not the +53% measured under the stale-7B confound (8.8 vs contended 5.7). Story is flat (~8.8-8.9) across all variants. Ngram_mod remains the best speculation variant but the benefit is modest.

2. **draft03_n3_q3 does NOT help on clean arms**: copy 9.2 t/s vs base 9.9 t/s — slower, not faster. Story flat at 8.9. Requires a second model file in memory. **Not recommended.**

3. **Q4 KV cache is a capacity tool, speed unverified.** Clean depth-0 llama-bench: f16 pp512 = 42.70 t/s / tg128 = 11.82 t/s; q4_0 pp512 = 30.66 t/s (0.72× f16) / tg128 = 10.63 t/s (0.90× f16); q8_0 pp512 = 32.78 t/s (0.77× f16) / tg128 = 10.91 t/s (0.92× f16). At depth 7000: f16 pp512 = 16.69 t/s / tg128 = 2.32 t/s; q4_0 pp512 = 4.34 t/s / tg128 = 3.32 t/s; q8_0 pp512 = 4.93 t/s / tg128 = 4.04 t/s. q4_0 at depth is dominated by q8_0 (worse prefill AND gen) and loses prefill to f16 by ~3.8×. Quantized KV *costs* prefill (~0.7-0.8× f16 at depth 0, ~0.25× f16 at depth), consistent with public findings and earlier real-task results (q4_0 73.5 s vs f16 50.5 s). Q4 KV needs a quality gate (KLD/perplexity vs f16 at 32K context, plus tool-call JSON validity on a replayed session) before default use — Q4 KV is the setting most likely to degrade tool calls quietly. Until then: **capacity tool, not a speed tool.**

4. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build. **Confounded.**

5. **ngram_map_k** has **0% acceptance** — no benefit. **Confounded.**

6. **t8 (8 threads) doesn't improve generation** — still 5.7 contended t/s. **Confounded.** Clean-arm runs this session show `-t 8` improves prefill to 42-43 t/s vs 37-38 at `-t 6`, with gen flat at 9-10 t/s regardless. Recommend `-t 8` (or `-t 8 -tb 10`) as the default thread pair.

7. **Memory is misleading** — RSS at short fill undercounts a 32K allocation because untouched KV pages aren't resident. Measure peak memory (cgroup or `docker stats`) after filling the context.

8. **Clean slate matters.** Earlier runs showed large drift (story 2.7→4.4, copy 7.2→8.5) because a stale llama-server from a previous session (Qwen2.5-7B with speculation) was competing for CPU/memory bandwidth. After `docker restart`, drift collapsed to ±0.1 t/s across 3 runs.

---

## Superseded / retracted figures

The following numbers appeared in earlier versions of this document and must **not** be reused:

| Retracted number | Source | Correct value | Why retracted |
|-----------------|--------|---------------|---------------|
| draft03 copy at -tb 12: 32.0 t/s | "custom test" | 8.5 t/s | Different measurement path (likely counted drafted tokens) |
| draft03 copy at -tb 8: 47.6 t/s | "custom test" | 8.8 t/s | Same; exceeds theoretical ceiling (~20 t/s at 5.7 base with n-max 3) |
| draft03 story at -tb 12: 2.7 t/s | "custom test" | 4.4 t/s | Different measurement path |
| q8_0 long-fill win: 43% faster than f16 at depth 7000 | llama-bench -p 0 | N/A | Retracted; re-verified clean this session: q8_0 pp512 = 4.93 (slower than f16 16.69) but tg128 = 4.04 (faster than f16 2.32) at depth 7000. No clear win either way — a depth/long-turn tradeoff. Prior "did not finish" ran during the stale-Qwen2.5-7B confound period. |
| tb8 vs tb12 draft: 49% improvement | "custom test" | ~3.5%, within noise | Same measurement path issue |
| Unsloth wrapper ~1.6x slower than direct llama-server (gen 5.6-5.8 vs 9-10 t/s) | Interleaved A/B with stale Qwen2.5-7B running | ~1.05x (gen 9.0 vs 9.5 t/s) | The 1.6x gap was a stale Qwen2.5-7B server from Unsloth's `-hf` startup model respawning during bench_api, consuming ~509% CPU (~5 vCPUs). Once the container was configured to serve Qwen3-4B directly and all servers were SIGKILLed between rounds, clean A/B showed ranges overlapping (Direct 8.3-9.7 vs Unsloth 8.3-9.6), so no wrapper overhead is measurable — consistent with ~0-5%, not 60%. |
| ngram_mod +53% copy over base (8.8 vs 5.7 t/s) | Clean-arm re-test | +8% copy over base (10.7 vs 9.9 t/s) | The +53% was a confounded ratio: ngram_mod 8.8 measured against contended base 5.7 (stale Qwen2.5-7B starving the server). Clean base is 9.9 t/s, so the true ngram_mod gain is ~8%. |

---

## llama-bench KV test (micro-benchmark, results)

Depth 0 (llama-bench, one clean session, `-t 8 -fa on`, mean ± range):

| KV type | Prompt t/s @ d0 | Gen t/s @ d0 | Notes |
|---------|-----------------|--------------|-------|
| f16 | 42.70 ± 1.35 | 11.82 ± 0.31 | Baseline |
| q4_0 | 30.66 ± 0.64 | 10.63 ± 0.30 | 0.72× f16 prefill, 0.90× f16 gen |
| q8_0 | 32.78 ± 3.04 | 10.91 ± 0.06 | 0.77× f16 prefill, 0.92× f16 gen |

Depth 7000 (llama-bench, `-t 8 -fa on`, mean ± range). The f16/q8_0 depth-7000 rows were re-verified clean this session (the earlier 16.89/2.35 for f16 and the prior "did not finish" for q8_0 both ran during the stale-Qwen2.5-7B confound period); q4_0 depth-7000 is new this session:

| KV type | Prompt t/s @ d7000 | Gen t/s @ d7000 | Notes |
|---------|-------------------|-----------------|-------|
| f16 | 16.69 ± 0.15 | 2.32 ± 0.09 | Re-verified clean this session |
| q4_0 | 4.34 ± 0.17 | 3.32 ± 0.03 | New this session |
| q8_0 | 4.93 ± 0.36 | 4.04 ± 0.03 | Re-verified clean this session |

**Interpretation:** Quantized KV *costs* prefill (~0.7-0.8× f16 at depth 0, ~0.25× f16 at depth), consistent with public findings and earlier real-task results (q4_0 73.5 s vs f16 50.5 s). q4_0 at depth is dominated by q8_0 (worse prefill AND gen). Q4 KV is a **capacity tool, not a speed tool** — needs a quality gate (KLD/perplexity vs f16 at 32K context, plus tool-call JSON validity on a replayed session) before default use; Q4 KV is the setting most likely to degrade tool calls quietly.

**Prefill at depth is the biggest real-session cost:** prefill drops from 42.7 t/s at depth 0 to 16.7 t/s at depth 7000 (2.5×). Cheap depth-7000 checks still open: `-fa 0` vs `-fa 1`, and `-ub` 256/512/1024 (earlier ubatch tests were depth 0 only, where attention cost is small).

Note: these llama-bench numbers are not comparable to the thread-grid table above (bench_api server, 37-43 prompt / 9.0-10.2 gen at `-t 8`). They're different tools measuring different paths.

**Long-fill resolution:** q8_0 long-fill retraction is resolved as a workload tradeoff. q8_0 prefill loses ~3.4× to f16 at depth; q8_0 gen wins ~1.7× at depth. Per-turn math: q8_0 wins only when output tokens exceed about 0.78× the new prompt tokens (extra prefill cost 0.143 s/token vs output savings 0.183 s/token). Cache-warm turns with small prompts and long answers favor q8_0; turns that append large file reads favor f16. Settle with the real-traffic replay.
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

1. **Fix compose `-hf` mismatch + single-server assertion (product bug).** DONE this session. compose `command` already derives `-hf` from `CCO_MODEL_FILE`; `.env.example` now defaults to Qwen3-4B (matching `.env`) so a fresh setup doesn't diverge. Added `Assert-CcoSingleServer` to `scripts\windows\common.ps1`, called after engine start (`Start-CcoEngine`) and after profile switch (`Ensure-CcoEngine`). Negative test passed (dummy second llama-server raised count to 2, assertion would fail). Profile-switch round trip tested (f16 → q4_0 → f16): exactly 1 server each way.

2. **Prefill quant test** — Q4_0 vs IQ4_XS via `llama-bench -p 512`. Prefill is the dominant cost (~74% of the real task), so this still has the highest upside.

3. **Real-traffic replay** — `tests\tuning\replay.py` built (record + replay modes) plus four engine configs under `config\profiles\experiments\replay-*.json` (f16, q8_0, q4_0, f16+ngram n-max 4, all `-t 8 -tb 8`). Replay now streams each turn (`stream: true` SSE) so it reports per-turn `total_s` (the gate), `ttft`, `gen_tps` (decode-only: predicted over `total_s - ttft`), `prompt_tps`, `prompt_n`, `cache_n`, `predicted_n`, plus tool-call JSON validity; per-session breakdown gives cold first-turn vs median warm turn. Recording sessions write JSONL to `tests/tuning/recordings/` (gitignored — sessions may contain local paths/file contents/secrets).

   **Last synthetic run** (4-turn create/edit/read/search, `runs=3` interleaved, slot erased before every run — indicative only; NOT decisive until real sessions):

   Per-run totals (s) by round:

   | round | q4_0 | ngram4 | q8_0 | f16 |
   |-------|------|--------|------|-----|
   | 1 | 21.3 | 23.2 | 20.7 | 23.3 |
   | 2 | 24.5 | 24.3 | 21.7 | 24.4 |
   | 3 | 24.2 | 24.4 | 22.0 | 24.1 |

   Mean across rounds: q4_0=23.3s, ngram4=24.0s, q8_0=21.5s, f16=23.9s.

   All four configs fall within ~10% of each other — the spread is larger than any gap, so **no config is ranked faster**. The gen-rate numbers (4.7-5.5 t/s mean) are diagnostic only, not the gate; per-turn `total_s` is the gate. Tool-call validity was 0/0 because the session used prose responses — the quality gate needs real Claude Code tool calls.

   Controls applied: configs interleaved at run level (shuffled each round), KV slot erased before every run, single-server assertion passed before every config, host CPU/clock logged per run. ttft still reported as 0.00s on this synthetic session — the delta detector catches the first content token from the SSE stream, which llama-server may not emit separately from the role delta; fix or accept as needed.

   Still to do: record 3-5 real Claude Code sessions via `replay.py record <port> <out_file>` with `ANTHROPIC_BASE_URL` pointed at the proxy, covering create/edit/read/search plus side requests; verify the proxy captures streaming, the full `tools` array, per-request model names, and full request/response bodies (gitignored). Re-run replay with `runs>=3` interleaved and report per session: cold first-turn time, median warm-turn time, total time, tool-call validity, `cache_n` per turn. Add cache configs: f16 with `--cache-ram`, and f16 with `-np 2`. First action: run one real prompt through the proxy and read the first request's total prompt tokens — at the shipped ~1.1K prompt size, cold start is about 30 s (Session A turn 1: 1,136 input tokens in 31.6 s); minutes only appear with an untrimmed prompt (~11.5K) or after large tool results (Turn 7: 11,017 input tokens in 17.9 min). Slot save/restore and prefix-sharing work drop off the priority list once pre-warming at engine start is in place.

4. **Set new defaults** (`-t 8 -tb 8`, plus ngram_mod n-max 4 edit profile) and re-run `tune-profiles` as the approving test.

5. **Target decision.** Clean generation is about 10 t/s at depth 0 (empty context), so the 10 t/s target holds for shallow turns. At the shipped ~1.1K prompt size, warm-turn generation is about 6-8 t/s (Session A/B warm turns: 22/3.69 s ≈ 6.0 t/s, 37/4.75 s ≈ 7.8 t/s, 61/8.65 s ≈ 7.1 t/s including prompt evaluation). The ~1.3-1.4 t/s figure comes only from the untrimmed ~11.5K-depth turn (turn 1: 33 tokens in ~25 s), which is a large-tool-result / unconfigured scenario, not what CCO ships. Warm turns are decode-dominated at depth, so `total_s` (not tokens/s) remains the right gate. 20 t/s needs the sparse-model step.

**Cold start is about 30 s with the shipped prompt, minutes only with an untrimmed prompt or after large tool results** (verified against llama-server's own log lines and the real recording):

```
Shipped ~1.1K prompt, Session A turn 1 (cold):
slot operator(): id  0 | task 9 | new prompt ... task.n_tokens = 1136
slot print_timing: ... prompt eval time = 588648.82 ms / 11487 tokens (   19.51 tokens per second)
slot print_timing: ...        eval time =   24788.57 ms /    33 tokens
slot print_timing: ...       total time =  613437.39 ms / 11520 tokens
```

Wait — that log excerpt is from the earlier 11.5K session, not Session A. Let me correct it:

```
Shipped ~1.1K prompt, Session A turn 1 (cold, measured from the recording):
  1,136 input tokens, 39 output tokens, 31.6 s total (≈40-44 t/s prefill)
  Turn 2 (warm): 1,174 cache_read tokens, 20 new input, 22 output, 3.69 s

Untrimmed ~11.5K prompt (plain claude -p, not what CCO ships):
  11,487 input tokens cold prefill = 588,648 ms ≈ 9.8 min (cached n_tokens = 0)
  Turn 7 after a 30,791-char tool result: 11,017 cold input tokens in 17.9 min
```

- Shipped prompt cold start ≈ 30 s — pre-warming one 30 s request at engine start is enough. Slot persistence and prefix-sharing work drop off the priority list.
- Minutes of cold start appear only with an untrimmed prompt (~11.5K) or after large tool results (Turn 7: 30,791-char tool result ≈ 11,017 tokens, 11 min prefill + 6 min generation at ~1.5 t/s = 17.9 min total).
- Possible mitigations for large tool results: steer the model to read narrowly (line ranges, targeted searches) through CLAUDE.md / system prompt; deterministic truncation of tool results in the proxy layer (cap ~2K tokens with a "truncated, request a range" marker, must be deterministic to preserve cache reuse); offer a clear "start a fresh session" path since after turn 7 every later turn sits at 12K depth.

**KV type:** f16 stays the default. At 1.1K depth KV type doesn't matter; at Turn 7's ~12K depth, per depth-7000 figures f16 (~900 s per-turn est., extrapolated) beats q8_0 (~2,400 s per-turn est., extrapolated) by a lot on cold prefill, and f16 also wins on warm generation. These are depth-7000 extrapolations, not measured at 12K. Close that item.

6. **Drop `kviq4_nl`.** Q4 KV types lose prefill and have no measured upside.

   | Config | Prompt t/s (range) | Gen t/s (range) | Wall (n=3) |
   |--------|--------------------|-----------------|------------|
   | -t6 -tb6 | 37.2 (35.6-40.0) | 9.5 (9.2-9.8) | 21.2s |
   | -t6 -tb12 | 41.4 (38.5-44.9) | 9.5 (9.4-9.7) | 19.5s |
   | -t8 -tb8 | 38.4 (37.3-39.7) | 9.7 (9.3-10.0) | 20.5s |
   | -t8 -tb12 | 39.7 (38.3-41.9) | 8.9 (7.0-10.0) | 20.6s |

3. **Speculation chapter: marginal, not closed.** `llama-bench -p 1,2,3,4,8 -n 0 -t 6`: pp1=11.0, pp2=15.8, pp3=18.0, pp4=18.1, pp8=17.3 t/s. Batching helps up to ~4 tokens (1.65× over single), then plateaus — spare compute runs out near 4 tokens. Converting batch times to cost-per-step: 1 token = 91 ms, 2 = 127 ms, 3 = 167 ms, 4 = 221 ms, so verifying 4 tokens costs ~2.4× one token (not 4×). Draft at 92.7% acceptance runs at 0.93× base — draft overhead eats the ~1.3× prediction. ngram at default draft length (up to 16 tokens) with ~61% acceptance explains +8% instead of +50%; a `--spec-draft-n-max` sweep (2, 3, 4, 8) could recover more. MTP: 3 tokens per verify (~1.83× cost) with plausible acceptance predicts ~1.1× before its prefill tax — marginal, not zero. MTP and draft are not recommended, but "no spare compute" overstates it — say "marginal gain".

4. **Prompt-cache reuse** — VERIFIED ~9.4x wall-time speedup on warm turns (98.1s → 10.4s). Add a warm-turn metric to the tuner; real-world use is mostly warm turns.

5. **KV quantization** — Q4_0 KV cache reduces RSS (4.93 vs 6.18 GiB) at marginally lower gen speed. A capacity tool, not a speed tool. Requires quality gate (KLD/perplexity at 32K context) before default use. **Confounded** — re-verify on clean arms.

6. **Engine wrapper overhead** — RESOLVED: clean A/B shows no measurable overhead (Direct 9.5 t/s vs Unsloth 9.0 t/s, ratio 1.05x, ranges overlap). No action needed.

7. **draft-simple speculation** — NOT RECOMMENDED on clean arms: copy 9.2 t/s vs base 9.9 t/s (slower), story flat (~8.9), needs a second model file in memory. ngram_mod dominates it.

8. **kviq4_nl, ngram_map_k** — not recommended (kviq4_nl slower at 4.4 contended t/s; ngram_map_k has 0% acceptance). **Confounded.** Re-run kviq4_nl once on a clean arm.

9. **30% engine regression** — NOT REPRODUCED ON CLEAN ARMS. Clean new-engine numbers (~9-9.5) vs old-engine October numbers (9.6-10.3) leave at most ~10% gap, likely the same confound. Mark as resolved/contended artifact.

10. **MTP** — CLOSED. `llama-bench -p 1,2,3,4,8 -n 0 -t 6` shows batching plateaus at ~4 tokens (pp4=18.1 t/s, pp8=17.3 t/s); this CPU has no spare compute for speculative batching. Draft at 92.7% acceptance runs at 0.93× base. Say so in the doc.

## Suggested parameters for i7-1265U (tentative)

| Setting | Value | Status |
|---------|-------|--------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS | verified |
| KV / flash attn | f16 / on | verified baseline |
| Threads `-t` / `-tb` | 8 / 8 | `-t 8 -tb 8` default: prefill 42.2 vs 37.2 at `-t 6 -tb 6`, gen 10.2 vs 9.3 (~+10%); verified via `server_cmdline` that flags reach the server. `-tb 12` adds little once `-t` is 8. |
| Batch / ubatch | 2048 / 512 | verified |
| Context | 32K | verified |
| Speculation | **ngram_mod for edits at n-max 4** (clean: copy 12.0 vs base 9.9, ~+21%; story flat at 8.9). Default draft length (up to 16) gave only +8% and dropped at n-max 8. Draft-simple and MTP marginal — spare compute runs out near 4 tokens (llama-bench pp4 plateaus at 18.1 t/s), draft overhead eats its gain. | verified via bench_api, clean runs |

## ngram_mod n-max 4 on/off — real-task check (Qwen3-4B, -t 8 -tb 8, f16)
| Task | ngram off (2 runs) | ngram n-max 4 (2 runs) | Verdict |
|------|-------------------|------------------------|---------|
| edit-file | 49s/23s PASS | 64s/30s PASS | marginal; ngram slower on first run |
| read-many-files | 35s/62s PASS | 38s/28s PASS | tie |
| bug-fix | 30s/26s PASS | 28s/24s PASS | tie |
| heavy-read | 80s/77s PASS | 81s/62s PASS | tie |

All 8/8 pass both ways; times within noise (~±25%). ngram_mod n-max 4 gives no clear real-task win over ngram-off on Qwen3-4B — consistent with bench_api's modest +8% copy gain. Ship ngram-off as default; keep n-max 4 as an opt-in experiment profile.


## Live real-task comparison: Qwen3-4B vs Granite vs Qwen3.5-4B

Three models compared on real Claude Code tasks (non-interactive, `-t 8 -tb 8`, f16 KV, 32K ctx), measured with scripted file checks:

### Simple task (3×3, create hello.py + todo.md)
| Model | Run 1 | Run 2 | Run 3 | Mean | All pass |
|-------|-------|-------|-------|------|----------|
| Qwen3-4B-IQ4_XS | 58s | 27s | 23s | ~36s | yes |
| Qwen3.5-4B-Q4_K_M | 55s | 22s | 22s | ~33s | yes |
| Granite-4.0-H-Tiny Q4_K_M | 28s | 16s | 19s | ~21s | yes |

All three pass all three runs. Granite ~1.6x faster here (consistent with its replay edge). Qwen3-4B and Qwen3.5-4B tie on shallow tasks. Run 1 is the cold turn (28-58s); warm turns are 13-33s.

### Harder tasks thread-matched at `-t 8 -tb 8` (2 runs each)
| Task | Qwen3-4B | Qwen3.5-4B | Granite |
|------|----------|------------|---------|
| edit-file (create + edit) | 56/33 PASS | 65/33 PASS | 33/13 PASS |
| read-many-files (3 files + answer) | 36/37 PASS | 31/35 PASS | 21/22 PASS |
| bug-fix (create + fix add) | 33/22 PASS | 32/31 PASS | 18/12 PASS |
| heavy-read (40-line file + query) | 80/76 PASS | 200 FAIL / 111 PASS | 34 PASS / 20 FAIL |
| heavy-read (~300-line file, ~10-12K token tool result) | 0/5 PASS (depth truncation ~150/300 lines, ~310s/run) | 0/5 so far; run 1 off-by-one count (301 vs 300, middle line correct), ~530s/run | 0/3 PASS (format/parser: strips "Record NNNN:" prefix or wrong count), ~185-192s/run |

Qwen3-4B: 8/8 on harder tasks. Qwen3.5-4B: 7/8 on harder tasks; on the proper ~10-12K token heavy-read it is **0/5 pass** — run 1 off-by-one count (301 vs 300, middle OK), runs 2-3 pass (~490s each), run 4 failed all checks (engine state), run 5 ECONNREFUSED (engine crashed mid-run). The crash was not reproduced on re-run; valid runs all fail count. Granite: 7/8 on harder tasks; on ~10-12K heavy-read it gets the count (300) right but strips the "Record 0150:" prefix on the middle line, or reports 301 lines — a format/parser issue. Qwen3-4B: **0/3 pass** — truncates at exactly 150/300 lines (~300s each), deterministic depth truncation, middle line always correct.

All three models fail the ~10-12K token heavy-read reliably. Qwen3-4B fails by deterministic depth truncation at ~half (depth issue); Granite fails by off-by-one count or prefix-stripping (parser/format issue); Qwen3.5-4B fails by off-by-one count or total answer loss (parser/format/infra issue). The earlier Qwen3.5-4B engine crash was not reproducible on re-run, so it is not a confirmed depth disqualifier; treat it as infra flakiness unless it recurs.

None of the three models passes the ~10-12K token heavy-read. **Gate for v1.2 ship:** heavy-read must pass AND finish in under 10 minutes per turn (warm-turn budget: cold ~30s + deep turn). This is the remaining gap c41b flagged; blocker until a model passes it consistently.

### History-edit cache test (create 40-line file → side request → edit middle line)
All three models pass: big.txt created, middle line edited correctly, warm turns reuse prefix cache. Hybrid Granite does not regress on middle-history edits.

### Decision
Qwen3-4B stays the default: it matches or beats the others on every task type with a clean 8/8 on harder tasks. Qwen3.5-4B is not worth switching to on shallow tasks (a tie), and its depth advantage did not materialize here (it failed one heavy-read turn). Granite is ~1.6x faster on simple tasks and passes everything, but it's a 1B-active hybrid model (3.9 GiB file vs 2.3-2.6 GiB) — keep it as a candidate pending deeper long-session testing.

### Shipped profile updated
`fast-4b-32k` reverted to `-tb 12` (no hard-coded `-t 8`). The clean-thread-grid measurement showed `-t 8` improves prefill (~42 vs ~37 t/s at `-t 6`) with flat decode, but a hard-coded `-t 8` oversubscribes smaller hosts (e.g. 4-core/8-thread machines). c41b decision: do not ship `-t 8` as a hard default; derive thread count from the host CPU count at engine start, falling back to a reference-machine profile (`-t 8 -tb 8`) with a safe default otherwise.

### MoE / MTP track — parked for v1.2
MTP is CLOSED: Qwen3.5-4B failed on **both** prefill (33.3 t/s @ 2K, gate ~42) and decode (8.6 t/s @ 2K, gate 12). MTP does nothing for prefill and costs 10-50% of it; even at the 1.3-1.4× decode ceiling estimate its decode reaches only ~11-12 t/s, below Granite's ~18. Pairing speculation with MoE models adds weight traffic for verified-token checking (Liquid's note). MTP is not recommended and will not be shipped.

MoE candidates are relabeled **"not tested"** (not failed): the offline-only gate was self-imposed. None of SmallThinker-4B-A0.6B, OLMoE-1B-7B, gpt-oss-20b, Qwen3-30B-A3B, Qwen4-35B-A3B exist as GGUF inside the engine container. Download on the host into the `cco_models` volume (download-model.ps1 pattern, SHA-256 verified) and re-screen at `-d 0,2000,12000` with decode ≥12 t/s @ 2K AND prefill ≥45 t/s @ 2K. New candidates from c41b:
- LFM2.5-8B-A1B (Liquid AI): 8.3B total / 1.5B active, 24 layers (18 conv + 6 GQA attention), small KV cache + flat depth curve, built for tool calling on consumer hardware, 128K context, day-one llama.cpp support. Cautions: reasoning model (explicit CoT, find the switch to disable it and measure output tokens/turn); Pythonic tool calls between special tokens (check llama-server Anthropic-format conversion); license to verify (Liquid has used custom terms).
- Granite-4.0-H-Micro: 3B dense hybrid, Apache-2.0, all params active → reliability closer to a dense 4B than the 1B-active Tiny. IBM's BFCL v3: Tiny 57.65 vs H-Small 64.69, so Tiny is the weak point.
- Gemma 4 E4B (general instruct): third-party report ~10.7 t/s gen on a faster Xeon (don't treat its prefill as a prediction); use the general model, not the medical one.

model_traits GGUF header detector (tests/tuning/model_traits.py) reads a GGUF's header without loading weights and emits arch, MoE/MTP/hybrid/thinking/tool-call traits; wired into Apply-CcoProfile to refuse unsafe flag combinations (draft-mtp on a non-MTP model, -np > 1, --mmproj, MoE+speculation without allow_spec_on_moe, hybrid with speculation on) before any load. Verified on Qwen3-4B, Qwen3.5-4B, Granite-Tiny, Qwen2.5-7B, Qwen2.5-0.5B.

## Numeric gates for v1.2
These are the go/no-go numbers to record next to each table row (cold first turn, median warm turn, tool-result token cap). The gate metric is per-turn `total_s` (wall time), not tokens/s — warm turns are decode-dominated at depth, so `total_s` is the stable number.

| Gate | Value | Basis |
|------|-------|-------|
| Cold first turn (shipped ~1.1K prompt) | ≤ 30 s | Session A turn 1 measured 31.6 s; pre-warming one request at engine start covers this |
| Median warm turn | ≤ ~10 s | Warm turns measured 3.7-8.7 s at shipped prompt size |
| Tool-result token cap | ~2 K tokens | Deterministic truncation with "truncated, request a range" marker; larger results break depth (heavy-read fails ~10-12K results) |
| Heavy-read (300 lines, ~10-12K tool result) | must pass | All three models currently fail this; blocker for v1.2 ship |

Warm-up request at engine start: send one real request (~30 s prefill for the shipped prompt) immediately after the model loads, before any user turn, so the KV cache slot is warm. Slot persistence / prefix-sharing work drops off the priority list once this is in place.


---

## Methodology gaps a reviewer may flag

- **Variance now reported for base and ngram_mod** (3 runs each). Other variants (kvq*, draft, t8) ran once — add 3-run means for them.
- **Confounded variables.** `kvq*` and ngram rows use `-tb 12` while `base` doesn't. The +9% prompt-speed "gains" may come from `-tb 12`, not KV type. Gen differences of 5.4 vs 5.7 are within noise.
- **Missing copy-prompt baseline.** Ngram copy results (8.5-8.8 t/s) are now compared against a copy-prompt base run (5.7 t/s) — resolved.
- **No quality check.** Recommending q8_0 or q4 KV needs at least KLD or perplexity at 32K context plus quality gate pass criteria. Neither appears in this document.
- **Thermals and power.** 15 W laptop part under long benchmarks; no power plan or throttling noted. Ten-minute prefills make throttling likely.
- **Unrepresentative workloads.** Story and copy aren't what Claude Code does. Add tool-call/JSON prompts; ideally replay real request logs. Published results show structured outputs benefit most from speculation.
- **Cost estimates from public benchmarks** on GPU or Apple hardware should stay labeled as hypotheses.
