$ErrorActionPreference = 'Stop'
# Load only function definitions, bypassing authentication and the upload loop.
$ast = [Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '../IntuneBrew_Runbook.ps1'), [ref]$null, [ref]$null)
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst]) {
        Invoke-Expression $node.Extent.Text
    }
}

$base = 'https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps'
$githubJsonUrls = @("$base/missing.json", "$base/down.json", "$base/reader.json")
$attempts = @{}
$delays = @()
function Start-Sleep { param($Seconds); $script:delays += $Seconds }
function Invoke-RestMethod {
    param($Uri, $Method, $TimeoutSec, $OperationTimeoutSeconds)
    if ($Method -ne 'Get' -or $TimeoutSec -ne 30 -or
        ($PSVersionTable.PSVersion -ge [version]'7.4' -and $OperationTimeoutSeconds -ne 30)) {
        throw 'Unexpected request or timeout'
    }
    $attempts[$Uri]++
    if ($Uri -like '*/down.json') { throw 'offline' }
    if ($Uri -like '*/missing.json') { $status = 404 }
    elseif ($attempts[$Uri] -eq 1) { $status = 429 }
    elseif ($attempts[$Uri] -eq 2) { $status = 503 }
    else { return @{ name = 'Reader'; version = '2'; bundleId = 'test.reader' } }
    $failure = [Exception]::new("HTTP $status")
    $failure | Add-Member NoteProperty Response @{ StatusCode = $status }
    throw $failure
}
function Get-AllMacOsApps {
    @{ id = 'reader'; displayName = 'Reader'; primaryBundleVersion = '1'
       primaryBundleId = 'test.reader'; publishingState = 'published' }
}
function Invoke-MgGraphRequest { throw 'Unexpected Graph request' }
function Get-RunbookCveAssessment { @{ Held = $false } }

$result = @(Get-IntuneApps)
$apps = @($result | Where-Object { $_ -isnot [string] })
if ($apps.Count -ne 1 -or $apps[0].Manifest.version -ne '2' -or $apps[0].LatestAppId -ne 'reader') {
    throw "Recovered manifest missing from partial discovery: $result"
}
if ($attempts["$base/missing.json"] -ne 1 -or $attempts["$base/down.json"] -ne 3 -or
    $attempts["$base/reader.json"] -ne 3 -or ($delays -join ',') -ne '1,2,1,2') {
    throw "Unexpected retries: $($attempts | ConvertTo-Json), delays: $delays"
}
$warnings = @($result | Where-Object { $_ -is [string] -and $_.Contains('[Warning]') })
if ($warnings.Count -ne 2 -or $warnings[0] -notlike '*/missing.json*Skipping*' -or
    $warnings[1] -notlike '*/down.json*Skipping*') { throw "Unexpected warnings: $warnings" }
