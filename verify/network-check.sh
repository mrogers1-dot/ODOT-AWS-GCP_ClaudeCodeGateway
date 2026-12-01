#!/bin/sh
# network-check: what the network check's one-off task runs (task 12, verification step
# 1). verify/network-check.ps1 passes it to sh -c in the token-refresher image and reads
# its output from CloudWatch Logs.
#
# It listens on LISTEN_PORT for the inbound test from the state network, then checks
# outbound: each of CHECK_URLS (space-separated), CHECK_DNS_NAME through the shared
# Resolver rule, and the public egress IP from EGRESS_IP_URL. Each check prints one line,
# "RESULT PASS <check> <details>" or "RESULT FAIL <check> <details>", and CHECKS_DONE
# follows the last. The listener keeps answering until LISTEN_SECONDS pass or ECS stops
# the task. The exit code is 0 only if every check passed.
#
# It writes no files, because the task's root filesystem is read-only.
set -u
listen_seconds=${LISTEN_SECONDS:-900}
curl_timeout=${CURL_TIMEOUT:-15}
failed=0
listener=
waiter=

pass() { echo "RESULT PASS $*"; }
fail() { failed=$((failed + 1)); echo "RESULT FAIL $*"; }

# ECS stops the task with SIGTERM. As process 1, the shell ignores it unless it's handled.
finish() {
  [ -n "$waiter" ] && kill "$waiter" 2>/dev/null
  [ -n "$listener" ] && kill "$listener" 2>/dev/null
  if [ "$failed" -eq 0 ]; then exit 0; fi
  exit 1
}
trap finish TERM INT

# The listener answers each connection with BANNER, so the caller knows it reached this
# task and not a firewall, and logs the caller's address. Port 443 is below 1024, so a
# non-root user can listen on it only because the task definition lowers
# net.ipv4.ip_unprivileged_port_start.
listener_py='
import os, socket, sys
port = int(os.environ.get("LISTEN_PORT", "443"))
banner = (os.environ.get("BANNER", "claude-gateway-network-check") + "\n").encode()
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    s.bind(("0.0.0.0", port))
    s.listen(16)
except OSError as e:
    print("RESULT FAIL listener port %d: %s" % (port, e.strerror), flush=True)
    sys.exit(1)
print("RESULT PASS listener port %d" % port, flush=True)
while True:
    c, addr = s.accept()
    print("INBOUND %s" % addr[0], flush=True)
    try:
        c.sendall(banner)
    except OSError:
        pass
    c.close()
'
python3 -c "$listener_py" &
listener=$!
# A listener that can't bind exits at once, having printed its RESULT FAIL line.
sleep 2
kill -0 "$listener" 2>/dev/null || failed=$((failed + 1))

# Any HTTP status counts: the check is whether TCP and TLS get through, not what the
# service answers.
for url in ${CHECK_URLS:-}; do
  result=$(curl -sS -o /dev/null -w 'HTTP_CODE=%{http_code}' --max-time "$curl_timeout" "$url" 2>&1)
  status=$?
  if [ "$status" -eq 0 ]; then
    pass "https $url http=${result##*HTTP_CODE=}"
  else
    message=$(printf '%s' "${result%HTTP_CODE=*}" | tr '\n' ' ' | sed 's/ *$//')
    fail "https $url curl exit $status: $message"
  fi
done

# A state name resolves only through the shared Resolver rule, and only to private
# addresses.
if [ -n "${CHECK_DNS_NAME:-}" ]; then
  addresses=$(timeout 20 getent ahostsv4 "$CHECK_DNS_NAME" | awk '{ print $1 }' | sort -u | tr '\n' ' ' | sed 's/ *$//')
  if [ -z "$addresses" ]; then
    fail "dns $CHECK_DNS_NAME no IPv4 address"
  else
    public=
    for a in $addresses; do
      case "$a" in
        10.* | 192.168.* | 172.1[6-9].* | 172.2[0-9].* | 172.3[01].*) ;;
        *) public="$public $a" ;;
      esac
    done
    if [ -z "$public" ]; then pass "dns $CHECK_DNS_NAME $addresses"; else fail "dns $CHECK_DNS_NAME $addresses: not all private"; fi
  fi
fi

# The address Google sees, which GCP needs if VPC Service Controls turn up (G2).
if [ -n "${EGRESS_IP_URL:-}" ]; then
  body=$(curl -sS --max-time "$curl_timeout" "$EGRESS_IP_URL" 2>&1)
  status=$?
  body=$(printf '%s' "$body" | tr '\n\r' '  ' | sed 's/^ *//; s/ *$//')
  if [ "$status" -ne 0 ]; then
    fail "egress-ip $EGRESS_IP_URL curl exit $status: $body"
  elif printf '%s' "$body" | grep -Eqx '([0-9]{1,3}\.){3}[0-9]{1,3}'; then
    pass "egress-ip $body"
  else
    fail "egress-ip $EGRESS_IP_URL answered something that isn't an IPv4 address: $(printf '%s' "$body" | cut -c1-60)"
  fi
fi

echo "CHECKS_DONE failed=$failed"

# Sleeps in the background, so a SIGTERM is handled at once instead of after the sleep.
sleep "$listen_seconds" &
waiter=$!
wait "$waiter"
waiter=
finish
