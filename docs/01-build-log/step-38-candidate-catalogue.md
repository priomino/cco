# Step 38 - Candidate model catalogue (v1.1.0, phase E preparation)

**Goal:** read the facts about candidate main models from the Hugging Face API (no downloads) to prepare the tuner's catalogue.

**What was done:** `config/catalog-seed.txt` (13 repositories) and `scripts/windows/catalog-probe.ps1`; a ceiling for generation speed = memory bandwidth (26 GB/s, calibrated on the 7B model) / (file size x active share for mixture-of-experts models). The first run had a PowerShell 5.1 pitfall (`Invoke-RestMethod` returns a JSON array as one object; assign to a variable before returning) and was fixed.

**Result (as reported, exit 0; the ceilings are upper bounds, real speeds are usually 10 to 25% lower):**

| Candidate | Licence tag | File | Ceiling (tokens/s) |
|---|---|---|---|
| Qwen3-4B-Instruct-2507 | apache-2.0 | Q4_K_M 2.33 GB; IQ4_XS 2.11 GB; Q3_K_M 1.93 GB | 11.2; 12.3; 13.5 |
| Qwen3-1.7B | apache-2.0 | Q4_K_M 1.03 GB | 25 |
| Qwen2.5-1.5B | apache-2.0 | Q4_0_4_4 0.87 GB | 30 |
| Qwen3-8B | apache-2.0 | Q4_K_M 4.68 GB | 5.6 |
| Phi-4-mini | no licence tag (research: MIT, to verify) | Q4_K_S 2.18 GB | 11.9 |
| gemma-3-4b-it | gemma | Q4_K_M 2.32 GB | 11.2 |
| Llama-3.2-3B | llama3.2 | 1.79 GB | 14.6 |
| Qwen2.5-3B, Coder-3B | other (research licence) | 1.5 to 1.7 GB | 15 to 17 |
| gpt-oss-20b (MoE, 3.6B active) | apache-2.0 | about 10.8 GB | 14 |
| Qwen3-30B-A3B-Instruct-2507 (MoE, 3.3B active) | apache-2.0 | Q3_K_M 13.7 GB; IQ4_XS 15.3 GB; Q4_K_M 17.3 GB | 15 to 18 |

Discovery found newer families: Qwen3.5 (4B, 9B, 35B-A3B), Qwen3.6 (35B-A3B, 35B-A3B-MTP, 27B), IBM Granite 4.2 (3B, 8B, 30B), SmolLM3-3B (all Apache-2.0), Devstral Small 2 24B (too large for CPU). The MoE models do not fit the 15 GiB Docker VM next to the other containers.