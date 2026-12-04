#!/bin/bash
# inspect-llama.sh - runs inside a running engine container (docker exec -i <name> bash -s).
# Prints the real command line and the relevant environment of the llama-server process, and its startup log.
found=0
for p in /proc/[0-9]*; do
  c=$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)
  case "$c" in
    */llama-server\ *)
      found=1
      echo "LLAMA_SERVER_PID=${p#/proc/}"
      echo "ARGS: $c"
      echo "ENV (LLAMA_ARG_*, UNSLOTH_CPU*, OMP_*):"
      tr '\0' '\n' < "$p/environ" 2>/dev/null | grep -E '^(LLAMA_ARG_|UNSLOTH_CPU|OMP_)' | sed 's/^/  /'
      ;;
  esac
done
[ "$found" -eq 1 ] || echo "NO_LLAMA_SERVER_PROCESS_FOUND"
LOG=$(ls -t /home/cco/.unsloth/studio/logs/llama-server/*.log 2>/dev/null | head -1)
echo "LOG: $LOG"
if [ -n "$LOG" ]; then
  grep -E 'n_threads|n_batch|n_ubatch|n_seq_max|n_ctx |n_ctx_seq|flash_attn|K \(|V \(|KV buffer|kv_unified|n_parallel|n_slots' "$LOG" | cut -c1-210 | head -30
fi
echo INSPECT_DONE