#!/usr/bin/env bash
# verify-offline.sh - Step 23: full session with the host network switched off.
# Usage (network OFF): bash scripts/mac/verify-offline.sh [--mode bare|lean|full] [--allow-online]
# Exit codes: 0 pass; 1 session failed; 2 Docker not answering; 5 the host network is not off (use --allow-online to run anyway).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

mode=''
allow_online=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) mode="$2"; shift 2 ;;
    --allow-online) allow_online=1; shift ;;
    *) echo "Unknown option: $1"; exit 3 ;;
  esac
done

demo="$(cd "$CCO_ROOT/.." && pwd)/cco-offline-demo"
result='NOT RUN'
function Finish() {
  local code="$1"
  bash "$SCRIPT_DIR/down.sh" >/dev/null 2>&1
  rm -rf "$demo" 2>/dev/null
  echo ''
  echo "RESULT: OFFLINE_TEST=$result EXIT=$code"
  echo '=== VERIFY-OFFLINE COMPLETE ==='
  exit $code
}

echo '=== Is the host network really off? ==='
dns=0; tcp=0; web=0
if getent hosts example.com >/dev/null 2>&1; then dns=1; fi
if (echo > /dev/tcp/1.1.1.1/443) >/dev/null 2>&1; then tcp=1; fi
if curl -fsS --max-time 5 -o /dev/null https://example.com 2>/dev/null; then web=1; fi
echo "DNS lookup works: $dns; TCP to 1.1.1.1:443 works: $tcp; HTTPS to example.com works: $web"
if [[ $dns -eq 1 || $tcp -eq 1 || $web -eq 1 ]]; then
  if [[ $allow_online -eq 0 ]]; then
    echo 'The network is NOT off. Switch off Wi-Fi and Ethernet (Airplane mode) and run again, or pass --allow-online.'
    result='NETWORK_NOT_OFF'; Finish 5
  fi
  echo 'WARNING: --allow-online given; the host network is still reachable, so this is not a strict offline test.'
else
  echo 'OK: no DNS, no TCP, no HTTPS from this host.'
fi

echo ''
echo '=== Docker and prerequisites ==='
echo "Host memory: $(mem)"
if ! docker version --format 'server={{.Server.Version}}' >/dev/null 2>&1; then
  echo 'Docker is not answering with the network off.'; result='DOCKER_DOWN'; Finish 2
fi

echo ''
echo '=== Demo project ==='
if [[ -d "$demo" ]]; then rm -rf "$demo"; fi
mkdir -p "$demo"
printf '{"name":"offline-demo","version":"3.1.4"}\n' > "$demo/package.json"
printf 'foo is here. foo again.\n' > "$demo/notes.txt"
echo "Created $demo"

echo ''
echo '=== Engine (offline) ==='
bash "$SCRIPT_DIR/up.sh" >/dev/null
up_rc=$?
if [[ $up_rc -ne 0 && $up_rc -ne 4 ]]; then echo 'The engine did not start offline; see above.'; result='ENGINE_FAILED'; Finish 1; fi

echo ''
echo '=== Claude Code session (offline, up to 40 minutes) ==='
prompt='Read package.json and tell me the version number. Then in notes.txt replace every word foo with bar, and finally show me notes.txt.'
args2=("$demo" --prompt "$prompt" --keep-engine)
if [[ -n "$mode" ]]; then args2+=(--mode "$mode"); fi
out=$(bash "$SCRIPT_DIR/claude.sh" "${args2[@]}" 2>&1)
echo "$out"
notes=''
if [[ -f "$demo/notes.txt" ]]; then notes=$(cat "$demo/notes.txt"); fi
edit_ok=0; version_ok=0
if echo "$notes" | grep -q 'bar' && ! echo "$notes" | grep -q 'foo'; then edit_ok=1; fi
if echo "$out" | grep -q '3\.1\.4'; then version_ok=1; fi
echo "notes.txt: $notes; edit ok: $edit_ok; version reported: $version_ok"

echo ''
echo '=== Engine log: attempts to reach the internet or warnings about being offline ==='
lg=$(docker logs --tail 6000 "$CCO_CONTAINER" 90 2>/dev/null | sed 's/sk-unsloth-[A-Za-z0-9_-]*/<key>/g' || true)
pat='ifconfig\.me|check-host|huggingface\.co|github\.com|pypi\.org|ollama\.com|Name or service not known|Temporary failure in name resolution|getaddrinfo|ConnectError|ConnectionError|offline|unreachable'
hits=$(echo "$lg" | grep -cE "$pat" 2>/dev/null || echo 0)
echo "matching lines: $hits"
echo "$lg" | grep -E "$pat" | head -15 | while IFS= read -r l; do
  if [[ ${#l} -gt 220 ]]; then echo "  ${l:0:220}"; else echo "  $l"; fi
done

if [[ $edit_ok -eq 1 && $version_ok -eq 1 ]]; then result='PASS'; Finish 0; else result='FAIL'; Finish 1; fi
