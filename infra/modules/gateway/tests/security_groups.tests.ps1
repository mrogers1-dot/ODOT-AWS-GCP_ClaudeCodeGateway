# Checks what terraform test can't see about the gateway module's security groups (task
# 10.3): that the module declares only the design's rules, each as its own resource, and
# no inline rules. security_groups.tftest.hcl checks each rule's values.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..\..\..\tests\TerraformCode.psm1') -Force
  # The module's own .tf files, not the test helpers under tests/.
  $script:code = Get-TerraformCode (Split-Path $PSScriptRoot -Parent)
  $script:ruleHeader = 'resource\s+"(aws_vpc_security_group_(?:ingress|egress)_rule|aws_security_group_rule)"\s+"([^"]+)"'
}

Describe 'infra/modules/gateway security groups' {
  It 'declares only the design''s six rules' {
    # Design, Security groups. aws_security_group_rule, the older resource, is never used.
    $rules = @([regex]::Matches($code, "(?m)^\s*$ruleHeader") | ForEach-Object { "$($_.Groups[1].Value).$($_.Groups[2].Value)" } | Sort-Object)
    $rules | Should -Be @(
      'aws_vpc_security_group_egress_rule.alb_to_service'
      'aws_vpc_security_group_egress_rule.service_https_out'
      'aws_vpc_security_group_egress_rule.service_to_database'
      'aws_vpc_security_group_ingress_rule.alb_https_from_state_network'
      'aws_vpc_security_group_ingress_rule.database_from_service'
      'aws_vpc_security_group_ingress_rule.service_from_alb'
    )
  }

  It 'makes each rule block one rule, with no count or for_each' {
    $bodies = @(Get-TerraformBlock $code $ruleHeader)
    $bodies.Count | Should -Be 6
    $bodies | Where-Object { $_ -match '(?m)^\s*(count|for_each)\s*=' } | Should -BeNullOrEmpty
  }

  It 'takes the state network prefix list from the settings instead of repeating its ID' {
    # The fixture uses the real ID, so security_groups.tftest.hcl can't tell (Requirement 10.3).
    [regex]::Matches($code, '\bpl-[0-9a-f]{8,}\b') | ForEach-Object Value | Should -BeNullOrEmpty
  }

  It 'declares the three groups with no inline rules' {
    # Inline rules and rule resources on one group overwrite each other. A group declared
    # with no egress loses AWS's default allow-all egress rule when Terraform creates it.
    $groups = @(Get-TerraformBlock $code 'resource\s+"aws_security_group"\s+"[^"]+"')
    $groups.Count | Should -Be 3
    $groups | Where-Object { $_ -match '(?m)^\s*(ingress|egress)\s*(\{|=)' } | Should -BeNullOrEmpty
  }
}
