# Step 37 - Draft-model speculation (v1.1.0)

**Goal:** test whether a separate small draft model speeds up generation of the 7B model.

**What was done:** `scripts/windows/fetch-model.ps1` downloaded `bartowski/Qwen2.5-0.5B-Instruct-GGUF` (Q4_K_M, 397,808,192 bytes, SHA-256 verified against Hugging Face) into the model volume; `tune-probe.ps1` measured `--spec-type draft-simple` with `--spec-draft-model` at up to 4, 8 and 16 draft tokens, and combined with `ngram-mod` (all with `-tb 12`). Lesson: with `powershell -File`, a comma-separated list arrives as one string (see troubleshooting).

**Result (as reported, exit 0; tokens per second):**

| Variant | Prose generation | Code-rewrite generation | Prompt processing |
|---|---|---|---|
| base | 6.0 | 6.3 | 20.9 |
| draft, up to 4 | 2.1 | 8.7 (acceptance 96%) | 18.1 |
| draft, up to 8 | 2.3 | 5.8 (88%) | 21.8 |
| draft, up to 16 | 1.4 | 7.1 (78%) | 20.6 |
| draft + ngram-mod, up to 8 | 1.7 | 7.4 | 21.9 |

Draft-model speculation is slower than no speculation on prose on this CPU and gains at most about 40% on code, no better than n-gram speculation (8.8, no prose cost, step 36). Probable cause (inference): each draft token costs a full pass of the small model, and verifying several tokens at once is compute-bound on this CPU. Draft models stay supported (status: slower on this CPU).