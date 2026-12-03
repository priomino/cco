#!/usr/bin/env bash
# mem-report.sh - read-only memory report: host RAM, Docker VM memory, biggest process groups, disks.
# Usage: bash scripts/mac/mem-report.sh
set -u

echo "=== macOS memory ($(date '+%Y-%m-%dT%H:%M:%S%z')) ==="
vm_stat | grep -E 'Pages free|Pages active|Pages inactive|Pages speculative|Pages wired down|Pages occupied by compressor|Page size' | while read -r line; do echo "  $line"; done

echo ""
echo "=== host process memory (private, MB) ==="
ps -arcwwwxo "pid,rss,comm" 2>/dev/null | sort -k2 -rn | head -14 | awk '{printf "  %s  %7d MB  %s\n", $1, int($2/1024), $3}'

echo ""
echo "=== Docker VM memory (from inside a container) ==="
docker run --rm -i --entrypoint sh alpine:3 sh -c 'grep -E "^MemTotal|^MemFree|^MemAvailable|^Cached|^SwapTotal|^SwapFree" /proc/meminfo | sed "s/^/  /"' 2>/dev/null || echo "  (could not read Docker VM memory)"

echo ""
echo "=== disks ==="
df -h / 2>/dev/null | awk '{print "  " $0}'
df -h "$HOME" 2>/dev/null | awk '{print "  " $0}'

echo ""
echo "RESULT: MEM_REPORT=DONE"
exit 0
