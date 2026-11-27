#!/bin/sh
# config-init: writes the gateway's configuration and its Google credential file from the
# task definition's environment, then exits. The gateway container starts only after this
# exits 0. The text is written exactly as given: the ${...} references in gateway.yaml are
# for the gateway to expand.
set -eu
umask 027
. /usr/local/lib/token-refresher/common.sh

for name in GATEWAY_YAML GCP_CREDENTIALS_JSON; do
  eval "value=\${$name:-}"
  if [ -z "$value" ]; then
    echo "write-config: $name is not set; nothing was written" >&2
    exit 1
  fi
done

printf '%s' "$GATEWAY_YAML" > "$gateway_yaml"
printf '%s' "$GCP_CREDENTIALS_JSON" > "$gcp_credentials"
chmod 0640 "$gateway_yaml" "$gcp_credentials"
echo "write-config: wrote $gateway_yaml and $gcp_credentials"
