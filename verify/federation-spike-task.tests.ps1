# Tests for verify/federation-spike.sh (tasks 13 and 17), the script the spike's one-off
# task runs. Each test runs it the way the task does: in the token-refresher image, as user
# 65532 on a read-only root filesystem, passed to sh -c. A second container on the same
# Docker network stands in for Google STS, IAM Credentials, and Vertex AI, and a stub aws,
# mounted ahead of the real one on PATH, stands in for AWS STS. The tests need a running
# Docker engine; without one they're skipped, and test.ps1 lists them as skipped.
#
# Run with .\test.ps1 at the repository root.
BeforeDiscovery {
  $dockerReady = $false
  if (Get-Command docker -ErrorAction SilentlyContinue) {
    $null = docker info --format '{{.ServerVersion}}' 2>$null
    $dockerReady = $LASTEXITCODE -eq 0
  }
}
Describe 'verify/federation-spike.sh (needs a running Docker engine)' -Skip:(-not $dockerReady) {
  BeforeAll {
    $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    Import-Module (Join-Path $root 'infra\tests\TerraformCode.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'NetworkCheck.psm1') -Force
    $script:spikeScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'federation-spike.sh'))
    $tag = (Read-Settings).images.aws_cli_image_tag
    $script:image = 'claude-gateway-federation-spike:test'
    $out = docker build --platform linux/amd64 --build-arg "AWS_CLI_IMAGE_TAG=$tag" -t $image (Join-Path $root 'images\token-refresher') 2>&1
    if ($LASTEXITCODE -ne 0) { throw "docker build failed:`n$($out -join "`n")" }

    # The stand-in for Google. Each endpoint checks the bearer token the step before it
    # returns, so a step that skipped its predecessor's result fails. A path under /fail/
    # answers as Google does when it refuses.
    $google = @'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs
class H(BaseHTTPRequestHandler):
    def reply(self, code, body):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        auth = self.headers.get("Authorization", "")
        p = self.path
        if p.startswith("/fail/sts"):
            return self.reply(400, {"error": "invalid_grant", "error_description": "The audience in ID Token does not match the expected audience."})
        if p.startswith("/fail/iam"):
            return self.reply(403, {"error": {"code": 403, "message": "Permission 'iam.serviceAccounts.getAccessToken' denied", "status": "PERMISSION_DENIED"}})
        if p.startswith("/fail/vertex"):
            return self.reply(404, {"error": {"code": 404, "message": "Publisher Model was not found or your project does not have access to it.", "status": "NOT_FOUND"}})
        if p.endswith("/v1/token"):
            f = parse_qs(body)
            ok = (f.get("grant_type") == ["urn:ietf:params:oauth:grant-type:token-exchange"]
                  and f.get("subject_token_type") == ["urn:ietf:params:oauth:token-type:jwt"]
                  and f.get("subject_token", [""])[0].count(".") == 2
                  and f.get("audience") == ["//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/claude-gateway-dev"])
            return self.reply(200, {"access_token": "federated-token", "token_type": "Bearer"}) if ok else self.reply(400, {"error": "invalid_request", "error_description": "bad exchange: " + body[:200]})
        if p == "/v1/projects/-/serviceAccounts/sa@p.iam.gserviceaccount.com:generateAccessToken":
            return self.reply(200, {"accessToken": "sa-token", "expireTime": "2026-12-09T20:00:00Z"}) if auth == "Bearer federated-token" else self.reply(401, {"error": {"code": 401, "message": "bad token " + auth}})
        if p == "/v1/projects/odot-claude/locations/us/publishers/anthropic/models/count-tokens:rawPredict":
            m = json.loads(body).get("model")
            return self.reply(200, {"input_tokens": 14}) if auth == "Bearer sa-token" and m == "claude-sonnet-5-5" else self.reply(400, {"error": {"code": 400, "message": "bad request " + auth + " " + str(m)}})
        self.reply(404, {"error": {"code": 404, "message": "no such path " + p}})
    def log_message(self, *a):
        pass
HTTPServer(("0.0.0.0", 8000), H).serve_forever()
'@
    # The stub aws: a token for this environment's audience, and AccessDenied for any
    # other, unless STUB_ISSUE_ANY is set. Its JWT has a real header and claims and a fake
    # signature.
    $script:stubDir = Join-Path $TestDrive 'stub'
    New-Item -ItemType Directory -Force $stubDir | Out-Null
    $stubAws = @'
#!/bin/sh
audience=
while [ $# -gt 0 ]; do
  [ "$1" = "--audience" ] && audience=$2
  shift
done
b64() { printf '%s' "$1" | base64 | tr -d '=\n' | tr '/+' '_-'; }
if [ "$audience" = "$OWN_AUDIENCE" ] || [ -n "${STUB_ISSUE_ANY:-}" ]; then
  printf '%s.%s.c2ln\n' "$(b64 '{"alg":"RS256","typ":"JWT"}')" "$(b64 "{\"aud\":\"$audience\",\"sub\":\"arn:aws:iam::577881328002:role/claude-gateway-dev-task\",\"iss\":\"https://example.tokens.sts.global.api.aws\"}")"
  exit 0
fi
echo "An error occurred (AccessDenied) when calling the GetWebIdentityToken operation: not authorized to perform: sts:GetWebIdentityToken" >&2
exit 254
'@
    [IO.File]::WriteAllText((Join-Path $stubDir 'aws'), ($stubAws -replace "`r`n", "`n"))
    [IO.File]::WriteAllText((Join-Path $TestDrive 'google.py'), ($google -replace "`r`n", "`n"))

    $script:net = "claude-gateway-fs-test-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    docker network create $net | Out-Null
    docker run -d --name "$net-google" --network $net --network-alias google -v "$((Join-Path $TestDrive 'google.py')):/srv/google.py:ro" `
      --entrypoint python3 $image /srv/google.py | Out-Null
    $deadline = (Get-Date).AddSeconds(30)
    do {
      Start-Sleep -Milliseconds 500
      $null = docker run --rm --network $net --entrypoint curl $image -s -o /dev/null -X POST http://google:8000/ 2>&1
    } until ($LASTEXITCODE -eq 0 -or (Get-Date) -gt $deadline)
    if ($LASTEXITCODE -ne 0) { throw 'The stand-in for Google didn''t start.' }

    # Runs federation-spike.sh as the task does, and returns its exit code and log.
    function Invoke-Spike([hashtable] $Environment = @{}) {
      $all = [ordered] @{
        GCP_TOKEN_AUDIENCE    = 'https://iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/claude-gateway-dev'
        OWN_AUDIENCE          = 'https://iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/claude-gateway-dev'
        OTHER_TOKEN_AUDIENCE  = 'https://iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/claude-gateway-prod'
        GOOGLE_PROVIDER       = '//iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/claude-gateway-dev'
        SERVICE_ACCOUNT_EMAIL = 'sa@p.iam.gserviceaccount.com'
        VERTEX_PROJECT_ID     = 'odot-claude'
        VERTEX_MODEL          = 'claude-sonnet-5-5'
        GOOGLE_STS_URL        = 'http://google:8000/v1/token'
        IAM_CREDENTIALS_URL   = 'http://google:8000'
        VERTEX_URL            = 'http://google:8000'
        PATH                  = '/stub:/usr/local/bin:/usr/bin:/bin'
      }
      foreach ($k in $Environment.Keys) { $all[$k] = $Environment[$k] }
      $envArgs = @($all.Keys | ForEach-Object { '-e'; "$_=$($all[$_])" })
      $lines = @(docker run --rm --network $net --user 65532:65532 --read-only -v "${stubDir}:/stub:ro" @envArgs --entrypoint /bin/sh $image -c $spikeScript 2>&1 | ForEach-Object { "$_" })
      [pscustomobject] @{ ExitCode = $LASTEXITCODE; Lines = $lines; Log = Read-NetworkCheckLog $lines }
    }
    function Get-Result($Run, [string] $Check) { @($Run.Log.Results | Where-Object Check -eq $Check)[0] }
  }

  AfterAll {
    docker rm -f "$net-google" 2>$null | Out-Null
    docker network rm $net 2>$null | Out-Null
  }

  It 'passes each step in order and names the token''s audience and subject, never the token' {
    $r = Invoke-Spike
    $r.ExitCode | Should -Be 0 -Because ($r.Lines -join "`n")
    $r.Log.Done | Should -BeTrue
    $r.Log.Failed | Should -Be 0
    ($r.Log.Results | ForEach-Object Check) | Should -Be 'aws-token', 'other-audience', 'google-sts', 'impersonation', 'vertex-count-tokens'
    $r.Log.Results | ForEach-Object { $_.Passed | Should -BeTrue -Because "$($_.Check): $($_.Detail)" }
    (Get-Result $r 'aws-token').Detail | Should -Match 'aud=https://iam\.googleapis\.com/projects/1/.*/providers/claude-gateway-dev sub=arn:aws:iam::577881328002:role/claude-gateway-dev-task'
    (Get-Result $r 'other-audience').Detail | Should -Match 'AccessDenied'
    (Get-Result $r 'vertex-count-tokens').Detail | Should -Match 'model=claude-sonnet-5-5 input_tokens=14'
    ($r.Lines -join "`n") | Should -Not -Match 'federated-token|sa-token|c2ln' -Because 'no token is logged'
  }

  It 'fails <Step> with Google''s own error, skips what depends on it, and exits 1' -ForEach @(
    @{ Step = 'google-sts'; Env = @{ GOOGLE_STS_URL = 'http://google:8000/fail/sts/v1/token' }; Says = 'invalid_grant: The audience in ID Token does not match'; Skipped = 'impersonation', 'vertex-count-tokens' }
    @{ Step = 'impersonation'; Env = @{ IAM_CREDENTIALS_URL = 'http://google:8000/fail/iam' }; Says = 'PERMISSION_DENIED Permission ''iam.serviceAccounts.getAccessToken'' denied'; Skipped = @('vertex-count-tokens') }
    @{ Step = 'vertex-count-tokens'; Env = @{ VERTEX_URL = 'http://google:8000/fail/vertex' }; Says = 'NOT_FOUND Publisher Model was not found'; Skipped = @() }
  ) {
    $r = Invoke-Spike $Env
    $r.ExitCode | Should -Be 1
    $r.Log.Done | Should -BeTrue
    $result = Get-Result $r $Step
    $result.Passed | Should -BeFalse
    $result.Detail | Should -Match ([regex]::Escape($Says))
    foreach ($s in $Skipped) { (Get-Result $r $s).Detail | Should -Match '^skipped:' }
    $r.Log.Failed | Should -Be (1 + @($Skipped).Count)
  }

  It 'fails when STS issues a token for the other environment''s audience' {
    $r = Invoke-Spike @{ STUB_ISSUE_ANY = '1' }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'other-audience').Passed | Should -BeFalse
    (Get-Result $r 'other-audience').Detail | Should -Match 'the task role must allow only its own audience'
    (Get-Result $r 'aws-token').Passed | Should -BeTrue
  }

  It 'fails the AWS token step with aws''s reason, and skips every Google step' {
    $r = Invoke-Spike @{ OWN_AUDIENCE = 'https://iam.googleapis.com/projects/1/locations/global/workloadIdentityPools/pool/providers/someone-else' }
    $r.ExitCode | Should -Be 1
    (Get-Result $r 'aws-token').Detail | Should -Match 'aws exited 254: .*AccessDenied'
    'google-sts', 'impersonation', 'vertex-count-tokens' | ForEach-Object { (Get-Result $r $_).Detail | Should -Match '^skipped:' }
  }
}
