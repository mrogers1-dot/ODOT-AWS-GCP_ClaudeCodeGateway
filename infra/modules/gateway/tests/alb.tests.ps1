# Checks what terraform test can't see about the gateway module's load balancer (task
# 10.5): that it has no listener but HTTPS, that the access log expiry covers every
# object, and that logging is turned on only once the bucket policy allows delivery.
# alb.tftest.hcl checks the values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
}

Describe 'infra/modules/gateway load balancer' {
  It 'has one listener, HTTPS, and no port 80 listener' {
    # Requirement 2.4: no listener on 80, so nothing redirects to HTTPS.
    $listeners = @([regex]::Matches($code, '(?m)^\s*resource\s+"aws_lb_listener"\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    $listeners | Should -Be @('https')
    $bodies = @(Get-TerraformBlock $code 'resource\s+"aws_lb_listener"\s+"https"')
    $bodies[0] | Should -Not -Match '(?m)^\s*(count|for_each)\s*='
  }

  It 'takes the listener''s certificate from the validation resource, so it waits until ACM issues it' {
    # The plan shows the same ARN either way; only the reference makes the listener wait.
    $listener = @(Get-TerraformBlock $code 'resource\s+"aws_lb_listener"\s+"https"')
    $listener[0] | Should -Match '(?m)^\s*certificate_arn\s*=\s*aws_acm_certificate_validation\.this\.certificate_arn\s*$'
  }

  It 'expires every object in the access log bucket' {
    # An unset filter prefix is computed, so the plan in alb.tftest.hcl can't show it.
    $lifecycle = @(Get-TerraformBlock $code 'resource\s+"aws_s3_bucket_lifecycle_configuration"\s+"alb_logs"')
    $lifecycle.Count | Should -Be 1
    $rules = @(Get-TerraformBlock $lifecycle[0] '(?m)^\s*rule')
    $rules.Count | Should -Be 1
    $rules[0] | Should -Match '(?m)^\s*filter\s*\{\s*\}' -Because 'an empty filter covers every object'
    $rules[0] | Should -Not -Match '(?m)^\s*prefix\s*='
  }

  It 'turns on access logging only after the bucket policy exists' {
    # Elastic Load Balancing checks it can write to the bucket when logging is turned on.
    $lb = @(Get-TerraformBlock $code 'resource\s+"aws_lb"\s+"this"')
    $lb.Count | Should -Be 1
    $lb[0] | Should -Match 'depends_on\s*=\s*\[\s*aws_s3_bucket_policy\.alb_logs\s*\]'
  }
}
