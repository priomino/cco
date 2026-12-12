# Step 36 - Second speed probe: explicit resets, ubatch, n-gram speculation (v1.1.0)

**Goal:** re-measure with explicit resets and test micro-batch size and the n-gram speculative modes with a code-rewrite benchmark.

**What was done:** `tests/tuning/bench_api.py` v2 (every load sends explicit values; applied settings are checked against expected ones; two benchmarks: "story" = normal text, "copy" = rewriting a 25-line Python snippet) and `scripts/windows/tune-probe.ps1` v2.

**Result (as reported, exit 0; tokens per second, noise about 5%):**

| Variant | Threads | ubatch | Story prompt | Story generation | Copy generation |
|---|---|---|---|---|---|
| base | 6/6 | 512 | 20.6 | 6.0 | 6.1 |
| tb12 (`-tb 12`) | 6/12 | 512 | 23.6 | 5.8 | 6.1 |
| tb12_ub1024 | 6/12 | 1024 | 23.4 | 5.9 | 6.0 |
| tb12_ub256 | 6/12 | 256 | 21.7 | 5.6 | 6.1 |
| base_check | 6/6 | 512 | reset check: all defaults restored (CHECK_OK) | | |
| ngram_simple | 6/12 | 512 | 23.6 | 5.9 | 8.8 (62% of drafted tokens accepted) |
| ngram_map_k | 6/12 | 512 | 22.5 | 5.9 | 6.0 (no drafts generated) |
| ngram_mod | 6/12 | 512 | 24.2 | 5.9 | 8.4 (6.6, then 10.2: the benchmark repeats the identical prompt, so the second run reuses n-grams) |

- Explicit values reset everything (`base_check`). Batch threads 12 give about 15% faster prompt processing. Micro-batch 1024 gives nothing, 256 is worse.
- N-gram speculation (`ngram-simple`, `ngram-mod`) speeds up code rewriting by about 40% and does not slow prose down. Prose generation stays at about 6 tokens per second in every variant (memory bandwidth).
- Each reload took 8 to 11 s; free Windows commit stayed between 0.6 and 1.6 GiB without crashes.