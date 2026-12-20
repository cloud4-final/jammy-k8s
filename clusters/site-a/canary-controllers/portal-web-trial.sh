#!/usr/bin/env bash
# Synthetic gate for the isolated trial. Calls the candidate Service only.
set -uo pipefail

BASE=${BASE:-http://portal-web-trial-canary.jammy.svc.cluster.local:8080}
AUTH=${PORTAL_CANARY_AUTH:?}
N=${N:-20}

fail() { echo "FAIL $*"; exit 1; }

code=$(curl -sS --max-time 1 -o /dev/null -w '%{http_code}' "$BASE/") || fail "unauth curl=$?"
[ "$code" = 401 ] || fail "unauth code=$code"

for ((i = 0; i < N; i++)); do
  (( SECONDS < 20 )) || fail "deadline 20s"
  out=$(curl -sS --max-time 1 -w '\n%{http_code}' -H "Authorization: Basic $AUTH" "$BASE/") || fail "curl=$?"
  code=${out##*$'\n'}
  [ "$code" = 200 ] || fail "code=$code"
  [[ $out == *'<p>canary-synthetic</p>'* && $out == *'<td>canary-asset</td>'* && $out == *'</html>'* ]] || fail "body"
done
echo OK
