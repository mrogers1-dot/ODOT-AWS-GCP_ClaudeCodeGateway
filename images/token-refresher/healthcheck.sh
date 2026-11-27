#!/bin/sh
# The token-refresher container's health check: healthy while the token file is non-empty
# and younger than max_token_age.
. /usr/local/lib/token-refresher/common.sh

if [ ! -s "$token" ]; then
  echo "healthcheck: $token is missing or empty"
  exit 1
fi
age=$(( $(date +%s) - $(stat -c %Y "$token") ))
if [ "$age" -ge "$max_token_age" ]; then
  echo "healthcheck: the token is $age s old, $max_token_age s or more"
  exit 1
fi
