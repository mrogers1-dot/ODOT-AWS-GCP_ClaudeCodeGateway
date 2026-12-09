#!/bin/sh
# federation-spike: what the federation spike's one-off task runs (tasks 13 and 17,
# verification step 3). verify/federation-spike.ps1 passes it to sh -c in the
# token-refresher image, with the environment's task role, and reads its output from
# CloudWatch Logs.
#
# It walks the gateway's path to Vertex AI by hand, one step at a time:
#   aws-token            an AWS token for GCP_TOKEN_AUDIENCE, RS256, 3600 s (Requirement 5.3)
#   other-audience       a token for OTHER_TOKEN_AUDIENCE, which the task role must refuse
#                        with AccessDenied (Requirement 8.3)
#   google-sts           Google STS exchanges the AWS token at GOOGLE_PROVIDER (5.5)
#   impersonation        the federated token gets an access token for SERVICE_ACCOUNT_EMAIL
#   vertex-count-tokens  Vertex AI count-tokens:rawPredict on the us endpoint, in
#                        VERTEX_PROJECT_ID, for VERTEX_MODEL (Requirement 5.1)
# Each step prints "RESULT PASS <step> <details>" or "RESULT FAIL <step> <details>", with
# Google's or AWS's own error text when it fails, and CHECKS_DONE follows the last. A step
# whose input an earlier step didn't produce fails as skipped. The tokens are never
# printed: only the AWS token's aud and sub claims, which the GCP team's provider matches.
# The exit code is 0 only if every step passed.
#
# It writes no files, because the task's root filesystem is read-only. The *_URL and
# AWS_STS_ENDPOINT variables exist for verify/federation-spike-task.tests.ps1.
set -u
curl_timeout=${CURL_TIMEOUT:-20}
aws_sts_endpoint=${AWS_STS_ENDPOINT:-https://sts.us-east-2.amazonaws.com}
google_sts_url=${GOOGLE_STS_URL:-https://sts.googleapis.com/v1/token}
iam_credentials_url=${IAM_CREDENTIALS_URL:-https://iamcredentials.googleapis.com}
vertex_url=${VERTEX_URL:-https://aiplatform.us.rep.googleapis.com}
failed=0

pass() { echo "RESULT PASS $*"; }
fail() { failed=$((failed + 1)); echo "RESULT FAIL $*"; }
one_line() { printf '%s' "$1" | tr '\n\r' '  ' | sed 's/  */ /g; s/^ //; s/ $//' | cut -c1-300; }

# The value at a dotted path in the JSON on standard input, or nothing.
json_get() {
  python3 -c '
import json, sys
try:
    v = json.load(sys.stdin)
    for k in sys.argv[1].split("."):
        v = v.get(k) if isinstance(v, dict) else None
    print("" if v is None else v)
except Exception:
    print("")
' "$1"
}

# Google's error text from the JSON on standard input: error.message, then
# error_description, then error, then the start of the body.
google_error() {
  python3 -c '
import json, sys
body = sys.stdin.read()
try:
    j = json.loads(body)
    e = j.get("error")
    if isinstance(e, dict):
        print("%s %s" % (e.get("status", ""), e.get("message", "")))
    else:
        print("%s: %s" % (e, j.get("error_description", "")))
except Exception:
    print(body[:200])
'
}

# Runs curl with "$@", setting $code to the HTTP status and $body to the response.
request() {
  response=$(curl -sS --max-time "$curl_timeout" -w '\nHTTP_CODE=%{http_code}' "$@" 2>&1)
  status=$?
  code=${response##*HTTP_CODE=}
  body=${response%HTTP_CODE=*}
  [ "$status" -eq 0 ] || code="curl-exit-$status"
}

get_token() {
  aws sts get-web-identity-token --region us-east-2 --endpoint-url "$aws_sts_endpoint" \
    --audience "$1" --signing-algorithm RS256 --duration-seconds 3600 \
    --query WebIdentityToken --output text 2>&1
}

# 1. This environment's AWS token, and its aud and sub claims.
token=
out=$(get_token "$GCP_TOKEN_AUDIENCE")
status=$?
if [ "$status" -eq 0 ] && [ "$(printf '%s' "$out" | tr -cd '.' | wc -c)" -eq 2 ]; then
  claims=$(printf '%s' "$out" | python3 -c '
import base64, json, sys
part = sys.stdin.read().strip().split(".")[1]
c = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
aud = c.get("aud")
print("aud=%s sub=%s" % (" ".join(aud) if isinstance(aud, list) else aud, c.get("sub")))
' 2>/dev/null)
  case "$claims" in
    "aud=$GCP_TOKEN_AUDIENCE sub="*) token=$(printf '%s' "$out" | tr -d '\n\r'); pass "aws-token $claims" ;;
    *) fail "aws-token STS issued a token whose claims aren't for $GCP_TOKEN_AUDIENCE: ${claims:-unreadable}" ;;
  esac
else
  fail "aws-token aws exited $status: $(one_line "$out")"
fi

# 2. The other environment's audience, which the task role must refuse.
out=$(get_token "$OTHER_TOKEN_AUDIENCE")
status=$?
if [ "$status" -eq 0 ]; then
  fail "other-audience STS issued a token for $OTHER_TOKEN_AUDIENCE; the task role must allow only its own audience"
elif printf '%s' "$out" | grep -q 'AccessDenied'; then
  pass "other-audience AccessDenied for $OTHER_TOKEN_AUDIENCE"
else
  fail "other-audience expected AccessDenied, but aws exited $status: $(one_line "$out")"
fi

# 3. Google STS: the AWS token for a federated token. The token goes in on standard input.
federated=
if [ -z "$token" ]; then
  fail 'google-sts skipped: no AWS token to exchange'
else
  request -X POST "$google_sts_url" \
    --data-urlencode 'grant_type=urn:ietf:params:oauth:grant-type:token-exchange' \
    --data-urlencode "audience=$GOOGLE_PROVIDER" \
    --data-urlencode 'scope=https://www.googleapis.com/auth/cloud-platform' \
    --data-urlencode 'requested_token_type=urn:ietf:params:oauth:token-type:access_token' \
    --data-urlencode 'subject_token_type=urn:ietf:params:oauth:token-type:jwt' \
    --data-urlencode 'subject_token@-' <<EOF
$token
EOF
  federated=$(printf '%s' "$body" | json_get access_token)
  if [ "$code" = 200 ] && [ -n "$federated" ]; then
    pass "google-sts $GOOGLE_PROVIDER accepted the AWS token"
  else
    federated=
    fail "google-sts http=$code from $google_sts_url: $(one_line "$(printf '%s' "$body" | google_error)")"
  fi
fi

# 4. IAM Credentials: the federated token for the service account's access token.
access=
if [ -z "$federated" ]; then
  fail 'impersonation skipped: no federated token'
else
  request -X POST "$iam_credentials_url/v1/projects/-/serviceAccounts/$SERVICE_ACCOUNT_EMAIL:generateAccessToken" \
    -H "Authorization: Bearer $federated" -H 'Content-Type: application/json' \
    -d '{"scope":["https://www.googleapis.com/auth/cloud-platform"],"lifetime":"600s"}'
  access=$(printf '%s' "$body" | json_get accessToken)
  if [ "$code" = 200 ] && [ -n "$access" ]; then
    pass "impersonation $SERVICE_ACCOUNT_EMAIL, expires $(printf '%s' "$body" | json_get expireTime)"
  else
    access=
    fail "impersonation http=$code for $SERVICE_ACCOUNT_EMAIL: $(one_line "$(printf '%s' "$body" | google_error)")"
  fi
fi

# 5. Vertex AI on the us endpoint: count-tokens costs nothing and sends no prompt worth
# keeping.
if [ -z "$access" ]; then
  fail 'vertex-count-tokens skipped: no service account token'
else
  request -X POST "$vertex_url/v1/projects/$VERTEX_PROJECT_ID/locations/us/publishers/anthropic/models/count-tokens:rawPredict" \
    -H "Authorization: Bearer $access" -H 'Content-Type: application/json; charset=utf-8' \
    -d "{\"model\":\"$VERTEX_MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"How many tokens are in this request?\"}]}"
  count=$(printf '%s' "$body" | json_get input_tokens)
  if [ "$code" = 200 ] && [ -n "$count" ]; then
    pass "vertex-count-tokens model=$VERTEX_MODEL input_tokens=$count on $vertex_url, project $VERTEX_PROJECT_ID"
  else
    fail "vertex-count-tokens http=$code for $VERTEX_MODEL in $VERTEX_PROJECT_ID: $(one_line "$(printf '%s' "$body" | google_error)")"
  fi
fi

echo "CHECKS_DONE failed=$failed"
[ "$failed" -eq 0 ]
