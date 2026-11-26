# Steps 42-43 - Memory report, first complete candidate run (v1.1.0)

**Goal:** understand the Windows memory picture and run the candidate pipeline end to end.

**Memory report (2026-10-22, after the VM restart with `autoMemoryReclaim=gradual`):** free commit 9.9 GiB of a limit of 31.5 GiB (the page file seems to be gone: the limit was 37.5 GiB on 2026-10-20), committed 21.7 GiB, 355 processes hold 16.6 GiB of private bytes (Godot 2.2, Chrome 2.0 in 23 processes, the Docker VM 1.9, three claude processes 1.8, WebView2 0.7), the Docker VM idles at 1.9 GiB (memory is returned), C: has 51.9 GiB free.

**Candidate run (Qwen3-4B-Instruct-2507 Q4_K_M, `tune-candidate.ps1` v2):** download and SHA-256 verified; the engine started with the candidate only; quality gate passed (conformance 10 of 10 with semantic rate 100%; bare file-creation PASS in 140 s against 87 to 95 s for the 7B); the candidate was deleted and `config/.env` restored. Total 2,170 s.

**Speed numbers are not usable:** base generation 3.5 and prompt processing 17.9 tokens/s (expected about 9 and 38), drifting down to 1.2 and 12 during the run, with many desktop applications open and the power state unknown. A clean re-run with a host snapshot next to each measurement is step 44.

**Memory findings:** the 4B model's KV cache at 32K context in f16 is about 4.8 GB (the 7B's: 1.75 GB), so the engine process grew to 8.5 GiB and Windows free commit fell by about 8.7 GiB per load. The load modes none, mmap and dio showed no clear difference in Windows free commit (1.1 to 2.0 GiB, noise about 0.5); inside the VM the llama-server process held 6.9 GiB with none or dio and 8.5 GiB with the default or mmap.