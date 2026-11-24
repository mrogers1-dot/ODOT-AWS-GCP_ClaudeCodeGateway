# Fails if Terraform code under infra/ declares a resource this project must never create
# or change:
#   - a way to the internet of its own: an internet gateway, NAT gateway, or egress-only
#     internet gateway (Requirements 12.2 and 14.3);
#   - an interface VPC endpoint, or any VPC endpoint but a gateway endpoint (Requirement 12.2);
#   - any Transit Gateway resource but the one VPC attachment: the Transit Gateway itself,
#     its route tables, routes, associations, and propagations (Requirements 10.3 and 12.2);
#   - a prefix list, Resolver rule, or Route 53 Profile, or a change to one. They belong to
#     DOT Netops, and this code only associates the VPC with them (Requirement 10.3).
# Data sources and associations are allowed.
#
# Run with .\test.ps1 at the repository root.

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot 'TerraformCode.psm1') -Force
  $script:infra = Split-Path $PSScriptRoot -Parent

  $script:forbidden = @{
    aws_internet_gateway                     = 'an internet gateway (Requirement 14.3)'
    aws_internet_gateway_attachment          = 'an internet gateway (Requirement 14.3)'
    aws_nat_gateway                          = 'a NAT gateway (Requirements 12.2, 14.3)'
    aws_egress_only_internet_gateway         = 'an egress-only internet gateway (Requirement 14.3)'
    aws_ec2_managed_prefix_list              = 'a prefix list, which DOT Netops owns (Requirement 10.3)'
    aws_ec2_managed_prefix_list_entry        = 'a prefix list entry, which DOT Netops owns (Requirement 10.3)'
    aws_route53_resolver_rule                = 'a Resolver rule, which DOT Netops owns (Requirement 10.3)'
    aws_route53profiles_profile              = 'a Route 53 Profile, which DOT Netops owns (Requirement 10.3)'
    aws_route53profiles_resource_association = 'a change to a Route 53 Profile, which DOT Netops owns (Requirement 10.3)'
  }

  # Returns "<file>: <type>.<name> is <reason>" for each forbidden resource in the .tf
  # files under $Path.
  function Find-ForbiddenResource([string] $Path) {
    $files = Get-ChildItem $Path -Recurse -File -Filter *.tf | Where-Object { $_.FullName -notmatch '[\\/]\.terraform[\\/]' }
    foreach ($file in $files) {
      $code = Get-TerraformCode $file.FullName
      foreach ($m in [regex]::Matches($code, '(?m)^\s*resource\s+"([^"]+)"\s+"([^"]+)"')) {
        $type, $name = $m.Groups[1].Value, $m.Groups[2].Value
        $reason = if ($forbidden.ContainsKey($type)) {
          $forbidden[$type]
        } elseif ($type -like 'aws_ec2_transit_gateway*' -and $type -ne 'aws_ec2_transit_gateway_vpc_attachment') {
          'a Transit Gateway resource other than the VPC attachment (Requirements 10.3, 12.2)'
        } elseif ($type -eq 'aws_vpc_endpoint') {
          # Gateway is the default type. Anything else, including a value Terraform
          # computes, could be an interface endpoint.
          $body = @(Get-TerraformBlock $code "resource\s+`"aws_vpc_endpoint`"\s+`"$([regex]::Escape($name))`"")[0]
          if ($body -match 'vpc_endpoint_type\s*=' -and $body -notmatch 'vpc_endpoint_type\s*=\s*"Gateway"') {
            'a VPC endpoint other than a gateway endpoint (Requirement 12.2)'
          }
        }
        if ($reason) { '{0}: {1}.{2} is {3}' -f [IO.Path]::GetRelativePath($Path, $file.FullName), $type, $name, $reason }
      }
    }
  }

  # Writes $Code to a .tf file in a new folder and returns the folder.
  function New-Sample([string] $Code) {
    $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory $dir | Out-Null
    Set-Content (Join-Path $dir 'sample.tf') $Code
    $dir
  }
}

Describe 'infra/' {
  It 'declares no forbidden resource' {
    Find-ForbiddenResource $infra | Should -BeNullOrEmpty
  }

  It 'declares one Transit Gateway VPC attachment, in the network stack' {
    # Requirement 12.2: the project's only Transit Gateway resource is the one attachment.
    $found = foreach ($file in Get-ChildItem $infra -Recurse -File -Filter *.tf | Where-Object { $_.FullName -notmatch '[\\/]\.terraform[\\/]' }) {
      foreach ($body in Get-TerraformBlock (Get-TerraformCode $file.FullName) 'resource\s+"aws_ec2_transit_gateway_vpc_attachment"\s+"[^"]+"') {
        [pscustomobject] @{ Stack = [IO.Path]::GetRelativePath($infra, $file.DirectoryName); Body = $body }
      }
    }
    @($found).Count | Should -Be 1
    $found.Stack | Should -Be 'network'
    $found.Body | Should -Not -Match '(?m)^\s*(count|for_each)\s*=' -Because 'one block must mean one attachment'
  }
}

Describe 'The forbidden resource check' {
  It 'finds <Code>' -ForEach @(
    @{ Code = 'resource "aws_nat_gateway" "x" {}' }
    @{ Code = 'resource "aws_internet_gateway" "x" {}' }
    @{ Code = 'resource "aws_internet_gateway_attachment" "x" {}' }
    @{ Code = 'resource "aws_egress_only_internet_gateway" "x" {}' }
    @{ Code = "resource `"aws_vpc_endpoint`" `"x`" {`n  vpc_endpoint_type = `"Interface`"`n}" }
    @{ Code = "resource `"aws_vpc_endpoint`" `"x`" {`n  vpc_endpoint_type = local.type`n}" }
    @{ Code = 'resource "aws_ec2_transit_gateway" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_route" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_route_table" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_route_table_association" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_route_table_propagation" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_prefix_list_reference" "x" {}' }
    @{ Code = 'resource "aws_ec2_managed_prefix_list" "x" {}' }
    @{ Code = 'resource "aws_ec2_managed_prefix_list_entry" "x" {}' }
    @{ Code = 'resource "aws_route53_resolver_rule" "x" {}' }
    @{ Code = 'resource "aws_route53profiles_profile" "x" {}' }
    @{ Code = 'resource "aws_route53profiles_resource_association" "x" {}' }
    @{ Code = "locals {}`n  resource `"aws_nat_gateway`" `"indented`" {}" }
  ) {
    Find-ForbiddenResource (New-Sample $Code) | Should -Not -BeNullOrEmpty
  }

  It 'allows <Code>' -ForEach @(
    @{ Code = 'data "aws_nat_gateway" "x" {}' }
    @{ Code = 'data "aws_ec2_managed_prefix_list" "x" {}' }
    @{ Code = 'data "aws_ec2_transit_gateway" "x" {}' }
    @{ Code = 'resource "aws_ec2_transit_gateway_vpc_attachment" "x" {}' }
    @{ Code = 'resource "aws_route53_resolver_rule_association" "x" {}' }
    @{ Code = 'resource "aws_route53profiles_association" "x" {}' }
    @{ Code = 'resource "aws_vpc_endpoint" "x" {}' }
    @{ Code = "resource `"aws_vpc_endpoint`" `"x`" {`n  vpc_endpoint_type = `"Gateway`"`n}" }
    @{ Code = 'resource "aws_vpc_endpoint_route_table_association" "x" {}' }
    @{ Code = '# resource "aws_nat_gateway" "commented_out" {}' }
  ) {
    Find-ForbiddenResource (New-Sample $Code) | Should -BeNullOrEmpty
  }
}
