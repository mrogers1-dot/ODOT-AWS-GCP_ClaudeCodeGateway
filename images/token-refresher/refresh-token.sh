#!/bin/sh
# token-refresher: keeps the token file holding a current AWS-signed token for Google
# Workload Identity Federation (design D3).
#
# Each failure logs TOKEN_REFRESH_FAILED, which the "Token refresh failing" alarm counts,
# and the current token stays in place. The token itself is never logged.
set -u
umask 027
. /usr/local/lib/token-refresher/common.sh

if [ -z "${GCP_TOKEN_AUDIENCE:-}" ]; then
  echo 'token-refresher: GCP_TOKEN_AUDIENCE is not set' >&2
  exit 1
fi

# ECS stops the container with SIGTERM. As process 1, the shell ignores it unless it's
# handled. Exit 0 so a restart policy doesn't restart a container ECS is stopping.
child=
trap 'echo "token-refresher: stopping"; [ -n "$child" ] && kill "$child" 2>/dev/null; exit 0' TERM INT

# Sleeps in the background, so a SIGTERM is handled at once instead of after the sleep.
pause() {
  sleep "$1" &
  child=$!
  wait "$child"
  child=
}

echo "token-refresher: refresh every $refresh_interval s, retry after $retry_interval s, call timeout $call_timeout s"
while :; do
  # The token goes to token.tmp, and only a complete token is renamed over the old one,
  # so the gateway never reads a partial file.
  error=$(timeout -k 5 "$call_timeout" aws sts get-web-identity-token \
    --region us-east-2 --endpoint-url https://sts.us-east-2.amazonaws.com \
    --audience "$GCP_TOKEN_AUDIENCE" --signing-algorithm RS256 --duration-seconds 3600 \
    --query WebIdentityToken --output text 2>&1 >"$token.tmp")
  status=$?
  value=$(cat "$token.tmp" 2>/dev/null)

  if [ "$status" -eq 0 ] && [ -n "$value" ]; then
    printf '%s' "$value" > "$token.tmp"
    mv -f "$token.tmp" "$token"
    echo 'token-refresher: wrote a new token'
    pause "$refresh_interval"
    continue
  fi

  rm -f "$token.tmp"
  case "$status" in
    0) reason='STS returned no token' ;;
    124 | 137) reason="the call timed out after $call_timeout s" ;;
    *) reason="aws exited $status: $(printf '%s' "$error" | tr '\n' ' ')" ;;
  esac
  echo "TOKEN_REFRESH_FAILED $reason; retrying in $retry_interval s"
  pause "$retry_interval"
done
