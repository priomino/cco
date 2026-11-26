# Step 46 - Engine profiles and the first real-task test (v1.1.0)

**Goal:** apply tuned settings automatically and measure them on the real task.

**What was done:** `config/profiles/*.json`, `profile-use.ps1`, `Apply-CcoProfile` (called from `Ensure-CcoEngine`), `apply_profile.py`, `test-profile.ps1`; the model of the winner (Qwen3-4B-Instruct-2507 IQ4_XS, 2,270,751,840 bytes) was downloaded and verified; `claude.ps1` passes the profile's context to Claude Code.

**Result (as reported):** the profile is applied by itself 6 s after the engine starts. The bare file-creation task took 54 s without the profile (first request, 1,144 tokens, at 34.1 tokens/s) and 68 s with `fast-4b-32k` (27.9 tokens/s). The profile combined 12 batch threads, a q8_0 KV cache and n-gram speculation; the micro-benchmarks had measured each setting alone (q8_0 costs about 19% of the prompt speed at 32K context, which the generation numbers hid). Lesson: settings are not additive and the real task is prompt-heavy, so combinations must be confirmed on the real task. The 7B model needed 87 to 95 s.