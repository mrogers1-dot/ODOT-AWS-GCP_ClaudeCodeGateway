# Runs terraform test in one stack, for test.ps1.

# Runs terraform init, without the backend, and terraform test in $Root. Returns an object
# whose Failed is $null, 'init', or 'test', and whose Output holds Terraform's output.
#
# Terraform's working files go in $DataDir, not the stack's own .terraform folder. Once an
# operator has set a stack up with its S3 backend, that folder records the backend, and
# Terraform reads the record even with -backend=false, which needs the backend's AWS
# profile. The tests use mock providers, so they need neither.
function Invoke-TerraformTest([Parameter(Mandatory)] [string] $Root, [Parameter(Mandatory)] [string] $DataDir) {
  $callerDataDir = $env:TF_DATA_DIR
  $env:TF_DATA_DIR = $DataDir
  try {
    $init = terraform "-chdir=$Root" init -backend=false -input=false -no-color 2>&1
    if ($LASTEXITCODE -ne 0) { return [pscustomobject] @{ Failed = 'init'; Output = $init } }
    $test = terraform "-chdir=$Root" test -no-color 2>&1
    [pscustomobject] @{ Failed = if ($LASTEXITCODE -ne 0) { 'test' }; Output = $test }
  } finally {
    if ($null -eq $callerDataDir) { Remove-Item env:TF_DATA_DIR -ErrorAction SilentlyContinue }
    else { $env:TF_DATA_DIR = $callerDataDir }
  }
}

Export-ModuleMember -Function Invoke-TerraformTest
