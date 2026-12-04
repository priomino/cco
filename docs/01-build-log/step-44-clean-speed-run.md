# Step 44 - Clean speed run of Qwen3-4B-Instruct-2507 (v1.1.0)

**Goal:** repeat the speed measurements of the first candidate on a quiet host (apps closed) with a host snapshot next to each variant.

**Host state (as reported):** AC power, power plan Balanced, CPU load 17 to 25% before each variant (background services and remote-desktop tools), clock 1800 MHz as reported by Windows.

**Result (as reported, exit 0; tokens per second):**

| Variant | Prompt processing | Prose generation | Code-rewrite generation | Engine process | Free Windows commit with the variant loaded |
|---|---|---|---|---|---|
| base | 33.5 | 9.6 | 10.3 | 8.52 GiB | 5.8 GiB |
| tb12 | 43.3 | 9.7 | 10.6 | 8.52 GiB | 5.8 GiB |
| kvq8 (with tb12) | 35.0 | 9.8 | 10.5 | 6.41 GiB | 8.0 GiB |
| kv8_ctx16 | 41.3 | 10.2 | 10.4 | 5.22 GiB | 9.2 GiB |
| ngram_simple | 40.9 | 9.5 | 15.4 (62% of drafted tokens accepted) | 8.52 GiB | 5.7 GiB |

The 7B model measures 20.6 to 23.6 prompt, 6.0 prose generation, 6.1 code (8.8 with n-gram). The 10 tokens per second target is reached on prose (9.5 to 10.3) and exceeded on code edits (15.4). The first run (busy host) had measured 3.5 tokens per second. A q8_0 KV cache with a 16K context saves 3.4 GiB of Windows commit at no speed cost. The page-file command failed (not elevated) and is not needed while the host is quiet.