$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot '../IntuneBrew.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
Set-Item Function:Test-Binding ([scriptblock]::Create($ast.ParamBlock.Extent.Text + "`n" + '$PSBoundParameters'))

function Assert-Binding($Actual, $Expected) {
    if ($Actual.Count -ne $Expected.Count) { throw "Unexpected bindings: $($Actual.Keys -join ', ')" }
    foreach ($name in $Expected.Keys) {
        if (-not $Actual.ContainsKey($name)) { throw "Missing $name. Bound: $($Actual.Keys -join ', ')" }
        if ((ConvertTo-Json -InputObject $Actual[$name]) -cne (ConvertTo-Json -InputObject $Expected[$name])) {
            throw "Unexpected value for $name = $($Actual[$name])"
        }
    }
}

# Published positional order in 1.0.1.
$positions = @('Upload', 'PreInstallScriptPath', 'PostInstallScriptPath', 'ConfigFile', 'AppNamePrefix',
               'AppNameSuffix', 'Search', 'BulkUpload', 'LocalJsonDirectory')
$values = @('alpha', './pre.sh', './post.sh', 'config.json', 'prefix', 'suffix', 'query', 'bulk.json', './apps')
$expected = @{ Upload = @('alpha') }
Assert-Binding (Test-Binding alpha) $expected
$expected.PreInstallScriptPath = './pre.sh'
$expected.PostInstallScriptPath = './post.sh'
Assert-Binding (Test-Binding alpha ./pre.sh ./post.sh) $expected
for ($i = 3; $i -lt $positions.Count; $i++) { $expected[$positions[$i]] = $values[$i] }
Assert-Binding (Test-Binding @values) $expected

try {
    Test-Binding @values extra
    throw 'Accepted a tenth positional argument.'
} catch [System.Management.Automation.ParameterBindingException] {
    if ($_.FullyQualifiedErrorId -notlike 'PositionalParameterNotFound,*') { throw }
}

Assert-Binding (Test-Binding -Upload alpha ./pre.sh -NonInteractive) @{
    Upload = @('alpha'); PreInstallScriptPath = './pre.sh'; NonInteractive = [switch]$true
}
$named = Test-Binding -LocalFilePath ./app.pkg -LocalFileConfig app.json -ScopeTagIds 1,2 -SecurityHoldLevel High
Assert-Binding $named @{
    LocalFilePath = './app.pkg'; LocalFileConfig = 'app.json'; ScopeTagIds = @('1', '2'); SecurityHoldLevel = 'High'
}
if ($named.ScopeTagIds -isnot [string[]]) { throw 'ScopeTagIds must bind as string[].' }

foreach ($parameter in (Get-Command Test-Binding).ParameterSets.Parameters) {
    $index = $positions.IndexOf($parameter.Name)
    if ([Math]::Max(-1, $parameter.Position) -ne $index) { throw "Unexpected position for $($parameter.Name): $($parameter.Position)" }
}
Write-Host 'Parameter binding matches the published positional order.'
