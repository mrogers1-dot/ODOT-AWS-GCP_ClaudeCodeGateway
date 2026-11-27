# Paths and intervals the token-refresher scripts share. Sourced by each script, not run.

# Files the task's containers share through the run-config and run-gcp volumes.
gateway_yaml=/run/gateway/gateway.yaml
gcp_credentials=/run/gcp/credentials.json
token=/run/gcp/token

# STS issues 3600-second tokens. A new one every 15 minutes keeps 45 minutes or more on
# the token in the file. The environment variables exist so tests can run in seconds;
# the task definition doesn't set them.
refresh_interval=${REFRESH_INTERVAL_SECONDS:-900}
retry_interval=${RETRY_INTERVAL_SECONDS:-60}
call_timeout=${TOKEN_CALL_TIMEOUT_SECONDS:-60}

# The health check fails once the token is this old: two missed refreshes.
max_token_age=1800
