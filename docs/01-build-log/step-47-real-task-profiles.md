# Step 47 - The real task per engine profile (v1.1.0)

**Goal:** confirm engine settings on the real task, not on micro-benchmarks.

**What was done:** `scripts/windows/tune-profiles.ps1` ran the bare file-creation task twice per profile (same model: Qwen3-4B-Instruct-2507 IQ4_XS, 32K context, quiet host with CPU load 2 to 25% from background services).

**Result (as reported, exit 0):**

| Profile | Runs (s) | Mean (s) | First-request prompt speed (tokens/s) |
|---|---|---|---|
| none (engine defaults) | 54 / 52 | 53 | 35.5 |
| x-tb12 | 47 / 47 | 47 | 41.7 |
| x-tb12-ngram | 48 / 49 | 48.5 | 42.0 |
| x-tb12-kv8 | 52 / 52 | 52 | 35.8 |
| x-tb12-kv8-ngram | 54 / 55 | 54.5 | 33.9 |

The two runs of each profile agree within 1 to 2 s. 12 batch threads alone are the fastest (11% faster than the defaults; the 7B needs 87 to 95 s); the q8_0 KV cache costs about 5 s on this prompt-heavy task, n-gram speculation about 1.5 s (the task's output is not copied text). The 68 s measured for the old `fast-4b-32k` in step 46 was partly a cold first run. The shipped `fast-4b-32k` is now IQ4_XS with an f16 KV cache, 32K context and 12 batch threads.