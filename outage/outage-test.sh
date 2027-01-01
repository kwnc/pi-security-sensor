#!/bin/bash
# Cuts the Pi off from Elastic for about 7 minutes, kills both Collectors on the
# way, and checks what is lost. Run on the Pi with sudo. Takes about 10 minutes.
#
# Needs the gateway. Lookups that wait in its memory to be merged are lost when it
# is killed. Everything else has to arrive, so the test counts those separately.
#
# It blocks all outgoing HTTPS from the Pi. SSH and Pi-hole keep working. The
# block is removed when the script ends, is stopped, or after 12 minutes at most.
set -euo pipefail

PI=otelcol-contrib
GW=otelcol-gateway
PI_METRICS=8888
GW_METRICS=8889
PIHOLE=192.168.1.50
DNSLOG=/var/log/pihole/pihole.log
MERGE_EVERY=60     # seconds, the interval in the gateway's config
BEFORE=20          # seconds of normal running first
SETTLE=15          # blocked, until nothing is on its way to Elastic any more
HOLD=25            # from the gateway's last merge to the kill, so lookups are waiting in memory
AFTER_KILL=345     # still blocked. Over 5 minutes, when a Collector gives up by default
CATCH_UP=300       # longest wait for the backlog to be sent
DNS_EVERY=2        # seconds between test lookups
SSH_EVERY=45       # seconds between failed logins: stays under the alert limit of 10 in 5 minutes
ON_THE_WAY=4       # lookups that may still be between the log and the gateway (up to 6 seconds)

[ "$EUID" -eq 0 ] || { echo "Run this with sudo."; exit 1; }
for c in nft dig ssh curl systemd-run; do
  command -v $c >/dev/null || { echo "Missing command: $c"; exit 1; }
done

RUN="t$(date +%H%M%S)"     # marks this run's events
START=$(date '+%F %T')
GEN=""

say() { echo "$(date +%T)  $*"; }

# One of a Collector's own counters, added up. 0 if it does not exist yet.
metric() {
  { curl -s --max-time 4 --retry 2 "http://127.0.0.1:$1/metrics" || true; } |
    awk -v m="otelcol_$2" -v t="${3:-}" '(index($0,m"{")==1 || index($0,m" ")==1) && (t=="" || index($0,t)) {s+=$NF} END {printf "%.0f\n", s}'
}
queued()  { metric "$1" exporter_queue_size 'data_type="logs"'; }
sending() { metric $GW_METRICS exporter_in_flight_requests 'data_type="logs"'; }
sent()    { metric $GW_METRICS exporter_sent_log_records; }
merged()  { metric $GW_METRICS dedup_processor_aggregated_logs_count; }
pid()     { systemctl show -P MainPID "$1"; }

# The numbers of this run's test lookups, as Pi-hole logged them.
numbers() { sed -nE "s/.*query\[A\] q([0-9]+)\.$RUN\.outage-test\.invalid from .*/\1/p" $DNSLOG; }
newest()  { numbers | awk '{n=$1} END {print n+0}'; }
count()   { numbers | awk -v a="$1" -v b="$2" '$1>=a && $1<=b {n++} END {print n+0}'; }

ruleset() { echo 'table inet outage_test {
  chain block_https { type filter hook output priority 0; policy accept; tcp dport 443 drop; }
}'; }
unblock() {
  nft delete table inet outage_test 2>/dev/null || true
  systemctl stop outage-test-failsafe.timer 2>/dev/null || true
}
cleanup() { [ -z "$GEN" ] || kill "$GEN" 2>/dev/null || true; unblock; }
trap cleanup EXIT
trap 'echo; echo "Stopped. The block is removed."; exit 130' INT TERM HUP

make_events() {
  local n=0 logins=0 t0=$SECONDS
  while :; do
    n=$((n+1))
    dig +tries=1 +time=2 @$PIHOLE "q$n.$RUN.outage-test.invalid" A >/dev/null 2>&1 || true
    if [ $((SECONDS-t0)) -ge $((logins*SSH_EVERY)) ]; then
      logins=$((logins+1))
      ssh -4 -o BatchMode=yes -o PubkeyAuthentication=no -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 \
        "outage-$RUN-$logins@127.0.0.1" true </dev/null >/dev/null 2>&1 || true
    fi
    sleep $DNS_EVERY
  done
}

echo "== Checking that the test can run"
for s in $GW $PI pihole-FTL; do systemctl is-active --quiet $s || { echo "$s is not running."; exit 1; }; done
ruleset | nft -c -f - || { echo "The block would not work on this system."; exit 1; }
dig +tries=1 +time=2 @$PIHOLE ready.invalid A | grep -q 'status: N' || { echo "Pi-hole does not answer."; exit 1; }
[ "$(metric $GW_METRICS receiver_accepted_log_records)" -gt 0 ] || { echo "The Pi's Collector does not send to the gateway."; exit 1; }
[ "$(sent)" -gt 0 ] || { echo "The gateway has not sent anything to Elastic yet."; exit 1; }

say "Creating test events, run $RUN"
make_events & GEN=$!
sleep $BEFORE

say "Blocking the connection to Elastic"
unblock
systemd-run --quiet --collect --unit=outage-test-failsafe --on-active=12min nft delete table inet outage_test
ruleset | nft -f -
sleep $SETTLE
sent_1=$(sent)

say "Waiting for the gateway to merge (up to $MERGE_EVERY seconds)"
merges=$(merged); on_disk=$(newest); waited=$SECONDS
while sleep 1; [ "$(merged)" -le "$merges" ]; do
  on_disk=$(newest)
  [ $((SECONDS-waited)) -lt $((MERGE_EVERY+15)) ] || { echo "FAIL: the gateway did not merge anything. Test stopped, block removed."; exit 1; }
done
risk_first=$((on_disk-ON_THE_WAY+1)); [ $risk_first -ge 1 ] || risk_first=1
sleep $HOLD
sent_2=$(sent); queue_kill=$(queued $GW_METRICS); pi_1=$(pid $PI); gw_1=$(pid $GW)

say "Killing both Collectors with $queue_kill bytes of events waiting in the gateway"
systemctl kill -s KILL $GW $PI
risk_last=$(newest)
queue_restart=0; back=no
for i in $(seq 1 30); do
  sleep 1
  pi_2=$(pid $PI); gw_2=$(pid $GW)
  [ "$pi_2" != 0 ] && [ "$pi_2" != "$pi_1" ] && [ "$gw_2" != 0 ] && [ "$gw_2" != "$gw_1" ] || continue
  back=yes
  queue_restart=$(queued $GW_METRICS)
  [ "$queue_restart" -eq 0 ] || break
done
if [ $back = no ]; then
  systemctl start $GW $PI || true
  echo "FAIL: a Collector did not come back by itself. Test stopped, block removed."; exit 1
fi
say "Both are back, the gateway with $queue_restart bytes waiting. Staying blocked for $AFTER_KILL seconds"
left=$AFTER_KILL
while [ $left -gt 0 ]; do
  step=$(( left < 30 ? left : 30 )); sleep $step; left=$((left-step))
  say "  waiting to be sent: $(queued $GW_METRICS) bytes"
done
sent_3=$(sent); queue_end=$(queued $GW_METRICS); queue_pi=$(queued $PI_METRICS)

say "Removing the block"
unblock; lifted=$SECONDS
sleep $BEFORE
kill "$GEN" 2>/dev/null || true; wait "$GEN" 2>/dev/null || true; GEN=""
stopped=$SECONDS

say "Waiting for the last merge and for the backlog to reach Elastic"
first=""; empty=0
while [ $((SECONDS-lifted)) -lt $CATCH_UP ]; do
  [ -n "$first" ] || [ "$(sent)" -eq 0 ] || first=$((SECONDS-lifted))
  if [ -n "$first" ] && [ $((SECONDS-stopped)) -ge $((MERGE_EVERY+10)) ] &&
     [ "$(queued $GW_METRICS)" -eq 0 ] && [ "$(sending)" -eq 0 ]; then empty=$((empty+1)); else empty=0; fi
  [ $empty -lt 2 ] || break
  sleep 6
done

echo "== Checking"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "ok:   $1"; else echo "FAIL: $1"; fail=1; fi; }
dropped=$(journalctl -u $GW -u $PI --since "$START" --no-pager -o cat | grep -ciE 'dropping data|rejecting data|no more retries' || true)
check "Nothing reached Elastic during the block"          "[ $sent_2 -eq $sent_1 ] && [ $sent_3 -eq 0 ]"
check "Both Collectors were killed and came back"         "systemctl is-active $GW && systemctl is-active $PI"
# New events arrive straight away, so "more than 0" would hide a lost backlog.
check "Events waiting on the gateway's disk survived"     "[ $queue_kill -gt 0 ] && [ $queue_restart -ge $((queue_kill/2)) ]"
check "The backlog kept growing until the end"            "[ $queue_end -gt $queue_restart ]"
check "The Pi's Collector kept delivering to the gateway" "[ $queue_pi -lt $((queue_end/4)) ]"
check "Neither Collector gave up on any event"            "[ $dropped -eq 0 ]"
check "The backlog was sent afterwards"                   "[ $empty -ge 2 ]"
check "The block is gone"                                 "! nft list table inet outage_test"
check "Pi-hole is still running"                          "systemctl is-active pihole-FTL"

logins=$(journalctl -t sshd-session --since "$START" --no-pager -o cat | grep -cE "^Connection closed by invalid user outage-$RUN-[0-9]+ " || true)
echo "info: the backlog reached $queue_end bytes"
echo "info: first events arrived about ${first:-?} seconds after the block was removed"

echo
echo "Now count them in Elastic: Discover, switch to ES|QL, paste this:"
echo
echo "FROM logs-*
| WHERE @timestamp > NOW() - 3 hours
| WHERE dns.question.name LIKE \"q*.$RUN.outage-test.invalid\" OR user.name LIKE \"outage-$RUN-*\"
| WHERE event.action IN (\"dns_query\", \"ssh_rejected\")
| DISSECT dns.question.name \"q%{number}.%{rest}\"
| EVAL part = CASE(event.action == \"ssh_rejected\", \"1 logins\", TO_INTEGER(number) < $risk_first, \"2 lookups before\", TO_INTEGER(number) <= $risk_last, \"3 lookups in memory\", \"4 lookups after\")
| EVAL times = COALESCE(TO_LONG(log_count), TO_LONG(1))
| STATS events = SUM(times), different = COUNT_DISTINCT(COALESCE(dns.question.name, user.name)) BY part
| SORT part"
echo
echo "Expected, the same number in both columns:"
echo "  1 logins              $logins"
echo "  2 lookups before      $(count 1 $((risk_first-1)))"
echo "  3 lookups in memory   0 to $(count $risk_first $risk_last), or no row at all: these may be lost"
echo "  4 lookups after       $(count $((risk_last+1)) 999999)"
echo

[ "$fail" -eq 0 ] && echo "OK: the Pi's side of the test passed" \
  || { echo "FINISHED WITH PROBLEMS: see the FAIL lines above."; exit 1; }
