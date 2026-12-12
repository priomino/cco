#!/bin/bash
# inspect-unsloth-source.sh - runs inside the engine image (no engine started): how does Unsloth treat the environment of llama-server?
SITE=$(find "$HOME/.unsloth/studio/unsloth_studio/lib" -maxdepth 3 -type d -name site-packages 2>/dev/null | head -1)
echo "SITE=$SITE"
echo "--- LLAMA_ARG mentions in Unsloth code (first 40) ---"
grep -rn --include='*.py' 'LLAMA_ARG' "$SITE/studio" "$SITE/unsloth_cli" 2>/dev/null | sed 's#.*/site-packages/##' | cut -c1-230 | head -40
echo "--- UNSLOTH_CPU_THREADS / OMP_NUM_THREADS (first 25) ---"
grep -rn --include='*.py' -E 'UNSLOTH_CPU_THREADS|OMP_NUM_THREADS' "$SITE/studio" "$SITE/unsloth_cli" 2>/dev/null | sed 's#.*/site-packages/##' | cut -c1-230 | head -25
echo "--- files that build the llama-server command line ---"
grep -rl --include='*.py' -e '--flash-attn' "$SITE/studio" 2>/dev/null | sed 's#.*/site-packages/##' | head -5
F=$(grep -rl --include='*.py' -e '--flash-attn' "$SITE/studio" 2>/dev/null | head -1)
if [ -n "$F" ]; then
  echo "--- environment handling in ${F#*/site-packages/} (lines mentioning env / environ / Popen / extra) ---"
  grep -n -E 'environ|env\[|env =|env=|Popen|extra_args|extra args|_EXTRA|ARGS' "$F" | cut -c1-200 | head -45
fi
echo "--- UNSLOTH_* names that look related to llama-server arguments ---"
grep -rhoE --include='*.py' 'UNSLOTH_[A-Z0-9_]*(LLAMA|ARGS|EXTRA|THREAD|BATCH)[A-Z0-9_]*' "$SITE/studio" "$SITE/unsloth_cli" 2>/dev/null | sort -u | head -30
echo SOURCE_SCAN_DONE