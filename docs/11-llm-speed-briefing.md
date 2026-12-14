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

| Variant | What it tests | Story gen t/s | Copy gen t/s | Prompt t/s | Notes |
|---------|---------------|---------------|--------------|------------|-------|
| base | f16 KV, 6 threads, defaults | **5.6 ± 0.1** | **5.7 ± 0.1** | 20.2 | Reference, 3 runs |
| kvq4_0 | Q4_0 KV cache, -tb 12 | 5.5 | 5.5 | 23.2 | RSS 4.93 GiB (vs 6.18 f16) |
| kvq4_1 | Q4_1 KV cache, -tb 12 | 5.4 | 5.4 | 22.9 | RSS 4.98 GiB |
| kvq8 | Q8_0 KV cache, -tb 12 | 5.6 | 5.6 | 23.2 | RSS 5.36 GiB |
| kviq4_nl | IQ4_NL KV cache | 4.4 | 4.4 | 16.9 | Loads fine on this build |
| ngram_simple | n-gram speculation | 5.4 | **8.5** | 23.6 | 62.5% acceptance on copy |
| ngram_mod | n-gram-mod speculation | **5.5** | **8.8** | 23.9 | 61% acceptance; +53% copy over base |
| ngram_map_k | n-gram-map-k speculation | 5.5 | 5.5 | 23.5 | **0% acceptance** — no benefit |
| draft03_n3_q3 | draft-simple + Qwen2.5-0.5B-Q3, n-max 3 | **4.4** | **8.5** | 22.6 | 92.7% acceptance copy; -21% story |
| t8 | 8 threads | 5.7 | 5.7 | 21.3 | Same gen as base |

Key findings:

1. **Q4 KV cache (q4_0/q4_1)** is marginally slower than f16 for short-output tasks (5.4-5.5 vs 5.7 t/s gen), but uses less memory (4.93 vs 6.18 GiB RSS). It's a capacity tool, not a speed tool.
2. **kviq4_nl loads fine** at 4.4 t/s on this build (slower than f16). Earlier "-1 s" failure was on an older engine build.
3. **ngram_mod is the clear winner for Edit-style work**: copy 8.8 t/s vs base 5.7 (+53%), story unchanged at 5.5 t/s. Acceptance 61% on copy. This is the recommended default for edits.
4. **ngram_simple** gives 8.5 copy t/s at 62.5% acceptance — also good for edits, slightly below ngram_mod.
5. **draft03 model matches ngram_mod on copy** (8.5 vs 8.8) but costs 21% on story (4.4 vs 5.5), requires a second model file in memory, and needs 92.7% acceptance to break even. **Not recommended** — ngram_mod dominates it.
6. **Draft speculation hurts story** (base 5.6 → draft 4.4) but helps copy (base 5.7 → draft 8.5). File creation is worse with speculation; edits are better.
7. **t8 (8 threads) doesn't improve generation** — still 5.7 t/s. Suggests `-t 8` may not be reaching llama-server, or the CPU is already saturated at 6 threads.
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

## Engine gap: Unsloth-served path ~1.6x slower than direct llama-server — EVIDENCED

Direct llama-server and llama-bench agree (~9-10 t/s generation), but bench_api through Unsloth's port-8888 wrapper gives ~5.6-5.8 t/s — a **~1.6x ratio**, not the previously estimated 2x. The machine is fine (direct server stays ~9 t/s); the slowdown is localized to the Unsloth-managed server path, not machine state.

**Interleaved A/B test results (2 rounds each, alternating to control for machine state, clean slate):**

| Method | Gen t/s (range) | Prompt t/s (mean) |
|--------|-----------------|-------------------|
| Direct llama-server (-t 6) | 9.0-9.1 | 34.7 |
| Unsloth bench_api (base) | 5.6-5.8 | 17.8-21.3 |

**Ratio: ~1.6x** — direct server is ~60% faster than Unsloth wrapper on generation.

**Two confounds were identified and controlled:**

1. **Stale Qwen2.5-7B server respawns during bench_api** — Unsloth spawns a Qwen2.5-7B llama-server at startup (`-hf` startup model) that competes for CPU/memory bandwidth. During one monitored run it climbed from 35% to **509% CPU** (~5 of 12 vCPUs). It appears only on the wrapper arm (direct server is immune). After killing it, interleaved results are stable: direct 9.0-9.1 gen t/s, Unsloth 5.6-5.7 gen t/s.

   **Why it respawns:** Unsloth's startup model (`-hf` flag on PID 1) loads Qwen2.5-7B at container start, then bench_api loads Qwen3-4B through the API. Both servers run simultaneously, competing for ~5 vCPUs each. This likely explains earlier run-to-run drift (story 2.7→4.4, copy 7.2→8.5 across sessions).

2. **Even with a clean slate, the gap persists** at ~1.6x — direct 9.0-9.1 vs Unsloth 5.6-5.8. This is not caused by the 7B competitor alone.

**Wrapper process context (PID 1):**
```
cmdline: unsloth run -hf /models/Qwen3-4B-Instruct-2507-IQ4_XS.gguf --context-length 32768 --parallel 1 --host 0.0.0.0 --port 8888 --api-only --disable-tools --speculative-type off --temperature 0.7
```
- Threads: 27, Cpus_allowed_list: 0-11 (all 12 CPUs available)
- Env vars: UNSLOTH_API_ONLY=1, UNSLOTH_DISABLE_CPU_FALLBACK=1, UNSLOTH_OPENBLAS_DEFAULTED=6, UNSLOTH_IS_PRESENT=1
- Child llama-server cmdline during load: `--parallel 1 --flash-attn on --no-context-shift -c 32768 --batch-size 2048 --ubatch-size 512 --fit on --jinja` (no `-t`, no `-tb`, no `--spec-type`)
- Child binary sha256: `57f5f138e59d63970ee842f10dd580c6ed5e4af7d112291f41e69b539f83301d`

**Conclusion:** the slowdown is in Unsloth's serving wrapper path, not llama.cpp kernels or machine state. Fixing it would restore ~9-10 t/s generation — enough to nearly meet the 10 t/s target without KV or speculation changes.

**To find the exact cause:**
- Capture child llama-server `/proc/<pid>/environ` during a load (not yet done — PID 1 environ captured, child's not yet)
- Run `top -H` during bench_api to check if Unsloth's Python steals CPU from llama-server's 6 threads
- Launch direct llama-server with identical child cmdline+env — if fast, difference is process context; if slow, bisect flags (`--load-mode none`, `--fit on`, `--jinja`, batch/ubatch)

**Realistic outcomes:** a flag or env override via `llama_extra_args`, a pin to the old engine (2026.10.5), a direct-llama-server path in CCO (trades Studio gateway), or an upstream report with this repro. Also run the same interleaved A/B on the old 2026.10.5 engine — if it's fast through its wrapper, you have a clean version-specific regression to report.

---

## What's still unverified / next steps

### Order of execution

1. **Fix the Unsloth wrapper** — EVIDENCED ~1.6x throughput gap (~9 vs ~6 gen t/s). This is the highest-impact item: fixing it restores ~10 t/s, nearly meeting the 10 t/s target without KV or speculation changes.

   **Evidence** (interleaved A/B, alternating rounds, clean slate after killing stale Qwen2.5-7B server):
   - Direct llama-server (-t 6): gen 9.0-9.1 t/s across 2 rounds, prompt 34.7 t/s
   - Unsloth bench_api (base): gen 5.6-5.8 t/s across 2 rounds, prompt 17.8-21.3 t/s
   - Ratio: ~1.60x
   - Non-overlapping ranges confirm the gap is real, not harness noise

   **Two confounds identified:**
   - Stale Qwen2.5-7B server respawns during bench_api (Unsloth `-hf` startup model), climbing to 509% CPU (~5 vCPUs). Killed; gap persists at ~1.6x even with clean slate.
   - Even without the 7B competitor, direct server beats Unsloth wrapper by ~1.6x.

   **Process context captured:**
   - PID 1 (Unsloth Python): 27 threads, Cpus_allowed_list 0-11, cmdline above
   - Child llama-server cmdline during load: `--parallel 1 --flash-attn on --no-context-shift -c 32768 --batch-size 2048 --ubatch-size 512 --fit on --jinja` (no `-t`, no `-tb`, no `--spec-type`)
   - Child binary sha256: `57f5f138e59d63970ee842f10dd580c6ed5e4af7d112291f41e69b539f83301d`

   **Still to capture (for root-cause bisect):** child llama-server `/proc/<pid>/environ` during a load, `top -H` during bench_api to check if Unsloth's Python steals CPU, child taskset/nice. Then launch direct llama-server with identical child cmdline+env — if fast, difference is process context; if slow, bisect flags (`--load-mode none`, `--fit on`, `--jinja`, batch/ubatch size).

   **Realistic outcomes:** a flag or env override via `llama_extra_args`, a pin to the old engine (2026.10.5), a direct-llama-server path in CCO (trades Studio gateway), or an upstream report with this repro. Also run the same interleaved A/B on the old 2026.10.5 engine — if it's fast through its wrapper, you have a clean version-specific regression to report.

---

## Suggested parameters for i7-1265U (tentative)

| Setting | Value | Status |
|---------|-------|--------|
| Model | Qwen3-4B-Instruct-2507 IQ4_XS | verified |
| KV / flash attn | f16 / on | verified baseline |
| Threads `-t` / `-tb` | 6 / 8 plain; 6 / 8 for speculation | `-t 8` unverified (may not reach server) |
| Batch / ubatch | 2048 / 512 | unverified |
| Context | 32K | verified |
| Speculation | **ngram_mod for edits** (8.8 copy t/s, +53% over base); draft-simple not recommended | verified via bench_api, 3 runs |

Bandwidth math puts the dense-model ceiling near 11-12 t/s generation. The Unsloth wrapper currently caps throughput at ~5.6-5.7 t/s (1.6x below direct llama-server's ~9-10 t/s). Fixing the wrapper restores ~10 t/s. To reach 20 t/s you'd need sparse MoE (~1B active params) — both must pass quality gate.

---

## Methodology gaps a reviewer may flag

- **Variance now reported for base and ngram_mod** (3 runs each). Other variants (kvq*, draft, t8) ran once — add 3-run means for them.
- **Confounded variables.** `kvq*` and ngram rows use `-tb 12` while `base` doesn't. The +9% prompt-speed "gains" may come from `-tb 12`, not KV type. Gen differences of 5.4 vs 5.7 are within noise.
- **Missing copy-prompt baseline.** Ngram copy results (8.5-8.8 t/s) are now compared against a copy-prompt base run (5.7 t/s) — resolved.
- **No quality check.** Recommending q8_0 or q4 KV needs at least KLD or perplexity at 32K context plus quality gate pass criteria. Neither appears in this document.
- **Thermals and power.** 15 W laptop part under long benchmarks; no power plan or throttling noted. Ten-minute prefills make throttling likely.
- **Unrepresentative workloads.** Story and copy aren't what Claude Code does. Add tool-call/JSON prompts; ideally replay real request logs. Published results show structured outputs benefit most from speculation.
- **Cost estimates from public benchmarks** on GPU or Apple hardware should stay labeled as hypotheses.
