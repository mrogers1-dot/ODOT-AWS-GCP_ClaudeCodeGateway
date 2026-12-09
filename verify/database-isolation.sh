#!/bin/sh
# database-isolation: what the database isolation check's one-off tasks run (task 19.1,
# verification step 9, Requirements 8.4 and 13.7). verify/database-isolation.ps1 passes it
# to sh -c in the token-refresher image, in one environment's app subnet with that
# environment's service security group, as its gateway tasks run, and reads its output
# from CloudWatch Logs.
#
#   own-database    a TCP connection to OWN_DB_HOST:DB_PORT, this environment's database,
#                   opens. It's the control: it shows the task can reach a database at all,
#                   so failing to reach the other one proves something.
#   other-database  a TCP connection to OTHER_DB_HOST:DB_PORT, the other environment's
#                   database, gets no answer within CONNECT_TIMEOUT seconds, or finds no
#                   route. A security group drops what it doesn't allow without a reply,
#                   so a connection, or a refusal, which only the host itself sends, means
#                   packets reached the other database.
# Each prints "RESULT PASS <check> <details>" or "RESULT FAIL <check> <details>", and
# CHECKS_DONE follows the last. The exit code is 0 only if both pass. Each connection is
# closed as soon as it opens, before anything is sent, so no database sees a login.
#
# It writes no files, because the task's root filesystem is read-only.
set -u
connect_timeout=${CONNECT_TIMEOUT:-10}
port=${DB_PORT:-5432}
failed=0

pass() { echo "RESULT PASS $*"; }
fail() { failed=$((failed + 1)); echo "RESULT FAIL $*"; }

# Prints "<outcome> <address> <detail>" for a TCP connection to argv[1]:argv[2] within
# argv[3] seconds. The outcome is connected, refused, timeout, unreachable, dns-error, or
# error; the address is "-" when the name didn't resolve.
probe_py='
import errno, socket, sys
host, port, timeout = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
try:
    address = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
except OSError as e:
    print("dns-error - %s" % e)
    sys.exit()
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(timeout)
try:
    s.connect((address, port))
    print("connected %s -" % address)
except socket.timeout:
    print("timeout %s no answer in %gs" % (address, timeout))
except ConnectionRefusedError:
    print("refused %s the host answered with a reset" % address)
except OSError as e:
    if e.errno in (errno.EHOSTUNREACH, errno.ENETUNREACH):
        print("unreachable %s %s" % (address, e.strerror))
    else:
        print("error %s %s" % (address, e))
finally:
    s.close()
'

# Sets $outcome, $address, and $detail for a connection to $1 on $port.
probe() {
  out=$(python3 -c "$probe_py" "$1" "$port" "$connect_timeout" 2>&1)
  outcome=${out%% *}
  rest=${out#* }
  address=${rest%% *}
  detail=${rest#* }
}

# 1. This environment's database: the connection must open.
probe "$OWN_DB_HOST"
case "$outcome" in
  connected) pass "own-database connected to $OWN_DB_HOST:$port ($address)" ;;
  *) fail "own-database expected a connection to $OWN_DB_HOST:$port, got $outcome $address: $detail" ;;
esac

# 2. The other environment's database: nothing may answer.
probe "$OTHER_DB_HOST"
case "$outcome" in
  timeout | unreachable) pass "other-database $OTHER_DB_HOST:$port $outcome $address $detail" ;;
  connected) fail "other-database connected to $OTHER_DB_HOST:$port ($address): the security groups let this environment reach the other's database" ;;
  refused) fail "other-database $OTHER_DB_HOST:$port refused the connection, so packets reached it ($address): the security groups let them through" ;;
  *) fail "other-database couldn't test $OTHER_DB_HOST:$port: $outcome $address $detail" ;;
esac

echo "CHECKS_DONE failed=$failed"
[ "$failed" -eq 0 ]
