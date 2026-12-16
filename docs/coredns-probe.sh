NAME=${NAME:-kubernetes.default.svc.cluster.local}
SERVER=${SERVER:-10.43.0.10}
EXPECTED=${EXPECTED:-}

probe() {
  proto=$1
  flag=""
  [ "$proto" = tcp ] && flag="+tcp"
  total=0; fail=0; run=0; maxrun=0; first=0; maxsec=0
  while true; do
    total=$((total+1))
    out=$(dig $flag +time=1 +tries=1 +noall +comments +answer "$NAME" @"$SERVER" 2>&1); rc=$?
    ans=$(echo "$out" | awk '/IN[[:space:]]+A[[:space:]]/{print $NF}' | head -n1)
    ok=0
    if [ $rc -eq 0 ] && echo "$out" | grep -q 'status: NOERROR' && [ -n "$ans" ]; then
      ok=1
      [ -n "$EXPECTED" ] && [ "$ans" != "$EXPECTED" ] && ok=0
    fi
    now=$(date +%s)
    if [ $ok -eq 1 ]; then
      if [ $run -gt 0 ]; then
        sec=$((now-first))
        [ $sec -gt $maxsec ] && maxsec=$sec
        echo "RECOVER $proto $(date -u +%H:%M:%S) stretch_queries=$run stretch_sec=$sec"
      fi
      run=0
    else
      fail=$((fail+1))
      [ $run -eq 0 ] && first=$now
      run=$((run+1))
      [ $run -gt $maxrun ] && maxrun=$run
      status=$(echo "$out" | sed -n 's/.*status: \([A-Z]*\).*/\1/p' | head -n1)
      echo "FAIL $proto $(date -u +%H:%M:%S) rc=$rc status=${status:-none} ans=${ans:-none} total=$total fail=$fail"
    fi
    [ $((total % 10)) -eq 0 ] && echo "SUMMARY $proto $(date -u +%H:%M:%S) total=$total fail=$fail max_stretch_queries=$maxrun max_stretch_sec=$maxsec current_run=$run"
    sleep 1
  done
}

echo "PROBE_START $(date -u +%Y-%m-%dT%H:%M:%SZ) name=$NAME server=$SERVER"
probe udp &
probe tcp &
wait
