#!/usr/bin/env bash
# Checks a running deployment from the outside.  Usage: ./scripts/smoke-test.sh https://your.domain.com
set -uo pipefail
URL="${1:?Usage: $0 <base-url>}"; URL="${URL%/}"
FAIL=0
check() { local name=$1 got=$2 want=$3; if [[ "$got" == *$want* ]]; then echo "  PASS  $name"; else echo "  FAIL  $name (got: ${got:0:80})"; FAIL=1; fi; }
req() { curl -sS -m 15 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null || echo 000; }

echo "Smoke test: $URL"
for _ in $(seq 1 20); do   # allow up to ~60 s for containers to finish starting
  [ "$(req "$URL/api/health")" = 200 ] && break; sleep 3
done
health=$(curl -sS -m 15 "$URL/api/health" 2>/dev/null || true)
check "GET /api/health is healthy"        "$health" '"status":"healthy"'
check "frontend page loads"               "$(curl -sS -m 15 "$URL/" 2>/dev/null)" "QuickNotes"
marker="smoke-$(date +%s)"
check "POST /api/notes creates a note"    "$(curl -sS -m 15 -X POST "$URL/api/notes" -H 'Content-Type: application/json' -d "{\"text\":\"$marker\"}" 2>/dev/null)" "$marker"
check "note is read back (PostgreSQL)"    "$(curl -sS -m 15 "$URL/api/notes" 2>/dev/null)" "$marker"
check "/metrics is NOT public"            "$(req "$URL/metrics")" 404
check "Grafana login page is reachable"   "$(req "$URL/grafana/login")" 200
echo "$health"
[ "$FAIL" -eq 0 ] && echo "SMOKE TEST PASSED" || echo "SMOKE TEST FAILED"
exit "$FAIL"
