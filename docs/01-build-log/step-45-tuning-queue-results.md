# Step 45 - Candidate queue results (v1.1.0)

**Goal:** test the remaining first-tier candidates unattended with the quiet-host guard.

**Result (as reported, 74 minutes, no crash, every candidate deleted afterwards; tokens per second):**

| Candidate | Gate | Conformance | Bare file task | Prose generation base / kv8+ctx16 | Prompt processing (tb12) | Code generation (n-gram) |
|---|---|---|---|---|---|---|
| Qwen3-4B-Instruct-2507 IQ4_XS | PASS | 100% | 53 s | 10.3 / 11.2 | 43.0 | 12.3 |
| Qwen3.5-4B Q4_K_M | PASS | 100% | 66 s | 8.4 / 8.9 | 35.7 | 11.8 |
| Granite 4.2 3B Q4_K_M | FAIL | 70% | 109 s | 12.1 / 12.4 | 48.5 | 11.1 |
| SmolLM3-3B Q4_K_M | FAIL | 40% | file task failed | 12.7 / 12.6 | 58.2 | 12.2 |
| Qwen3-1.7B Q4_K_M | FAIL | 90% | file task failed | 22.8 / 22.1 | 113 | 14.2 |

Reference: Qwen3-4B-Instruct-2507 Q4_K_M 9.6 / 10.2 prose, 43.3 prompt, 15.4 code (gate passed earlier); Qwen2.5-7B 6.0 prose, 23.6 prompt, 8.8 code, task 87 to 95 s. The task times were measured with the engine's default settings. Winner: Qwen3-4B-Instruct-2507 IQ4_XS. The quality floor of this family is about 4B. N-gram speculation adds 8 to 45% on code edits depending on the model and costs nothing on prose for the 4B models, but slows very fast models (1.7B prose 22.8 to 17.9).