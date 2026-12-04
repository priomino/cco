# Step 35 - First speed probe through the API (v1.1.0, phase A)

**Goal:** test reloading the model through `POST /api/inference/load` with `llama_extra_args` and measure prompt-processing and generation speed per setting.

**What was done:** `tests/tuning/bench_api.py` ran inside the engine container (key never leaves it) and `scripts/windows/tune-probe.ps1` drove it; settings were read back from llama-server's startup log; each variant: three trials with a unique prompt of about 500 tokens, 48 generated tokens at temperature 0; the first trial was excluded from the average.

**Result (as reported, exit 0):**

| Variant | Threads (generate / prompt) | Prompt tokens/s | Generation tokens/s |
|---|---|---|---|
| baseline | 6 / 6 | 19.3 | 5.9 |
| `-t 8` | 8 / 8 | 19.7 | 6.1 |
| `-t 6 -tb 12` | 6 / 12 | 22.3 | 5.9 |
| q8_0 KV cache (contaminated, see below) | 6 / 12 | 21.3 | 6.0 |

- Reloading through the API takes 8 to 10 s (a container start takes about 32 s).
- Batch threads 12 raise prompt processing by about 15% at no cost to generation. Generation stays at about 6 tokens per second whatever the thread count: memory-bandwidth bound (6 t/s times 4.36 GB is about 26 GB/s).
- Unsloth keeps the previous load's `llama_extra_args` when a load omits them: the q8_0 variant reported 12 batch threads without asking for them. Every load must send explicit values (an empty `llama_extra_args` list clears them); `bench_api.py` v2 does this and checks the applied settings.
- Trial-to-trial noise is about 5%.