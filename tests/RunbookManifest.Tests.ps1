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

$script:unpublishedWarnings = @()
$result = @(Get-IntuneApps)
$apps = @($result | Where-Object { $_ -isnot [string] })
if ($apps.Count -ne 1 -or $apps[0].Manifest.version -ne '2' -or $apps[0].LatestAppId -ne 'reader') {
    throw "Recovered manifest missing from partial discovery: $result"
}
if ($attempts["$base/missing.json"] -ne 1 -or $attempts["$base/down.json"] -ne 3 -or
    $attempts["$base/reader.json"] -ne 3 -or ($delays -join ',') -ne '1,2,1,2') {
    throw "Unexpected retries: $($attempts | ConvertTo-Json), delays: $delays"
}
$warnings = $script:unpublishedWarnings
if ($warnings.Count -ne 2 -or $warnings[0] -notlike '*/missing.json*Skipping*' -or
    $warnings[1] -notlike '*/down.json*Skipping*') { throw "Unexpected warnings: $warnings" }

# A long outage must not start a fresh retry sequence for every manifest.
# Exercise the boundary without delaying the test or replacing discovery.
$githubJsonUrls = @("$base/reader.json", "$base/later.json", "$base/last.json")
$timer = @{ Elapsed = [TimeSpan]::FromMinutes(14) }
function Invoke-RestMethod {
    param($Uri)
    $attempts[$Uri]++
    $timer.Elapsed = [TimeSpan]::FromMinutes(15)
    return @{ name = 'Reader'; version = '2'; bundleId = 'test.reader' }
}
$script:unpublishedWarnings = @()
$apps = @(Get-IntuneApps -CatalogTimer $timer | Where-Object { $_ -isnot [string] })
if ($apps.Count -ne 1 -or $apps[0].LatestAppId -ne 'reader' -or
    $attempts["$base/later.json"] -or $attempts["$base/last.json"] -or
    $script:unpublishedWarnings.Count -ne 1 -or $script:unpublishedWarnings[0] -notlike '*remaining 2 entries*') {
    throw 'The deadline did not retain the exact match and report the unread catalog entries.'
}
function Get-AllMacOsApps {
    @{ id = 'reader'; displayName = 'Renamed'; primaryBundleVersion = '1'
       primaryBundleId = 'test.reader'; publishingState = 'published' }
}
$timer.Elapsed = [TimeSpan]::FromMinutes(14)
$script:unpublishedWarnings = @()
$apps = @(Get-IntuneApps -CatalogTimer $timer | Where-Object { $_ -isnot [string] })
if ($apps.Count -or !($script:unpublishedWarnings -match 'Ambiguous bundle ID')) {
    throw 'The deadline allowed a renamed match in an incomplete catalog.'
}

# A shared inventory failure is one failed read, regardless of catalog size.
$script:inventoryReads = 0
function Get-AllMacOsApps {
    $script:inventoryReads++
    $failure = [Exception]::new('Access denied')
    $failure | Add-Member NoteProperty Response @{ StatusCode = 403 }
    throw $failure
}
$script:unpublishedWarnings = @()
$apps = @(Get-IntuneApps | Where-Object { $_ -isnot [string] })
if ($apps.Count -or $script:inventoryReads -ne 1 -or $script:unpublishedWarnings.Count -ne 1 -or
    $script:unpublishedWarnings[0] -notlike '*inventory*HTTP 403*Skipping all*') {
    throw 'Inventory failure was retried or its cause was hidden.'
}

# Names must be matched locally, including URL delimiters and apostrophes.
$githubJsonUrls = @("$base/special.json", "$base/absent.json", "$base/reader.json")
function Get-AllMacOsApps {
    @{ id = 'reader'; displayName = 'Reader'; primaryBundleVersion = '1'
       primaryBundleId = 'test.reader'; publishingState = 'published' }
}
function Get-GitHubAppInfo {
    $name = if ($args[0] -like '*/special.json') { "Editor's App & Co #1" }
            elseif ($args[0] -like '*/absent.json') { 'Absent' } else { 'Reader' }
    @{ name = $name; version = '2' }
}
function Invoke-MgGraphRequest {
    param($Uri, $Method)
    $script:vppReads++
    if ($Uri -like '*macOsVppApp*' -and $Uri -notlike '*displayName eq*') {
        return @{ value = @(); '@odata.nextLink' = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps?$skiptoken=more' }
    }
    if ($Uri -notlike '*skiptoken=more' -or $failPage) { throw 'VPP page failed' }
    @{ value = @(@{ displayName = "EDITOR'S App & Co #1" }) }
}
foreach ($failPage in $false,$true) {
    $script:vppReads = 0
    $script:unpublishedWarnings = @()
    $apps = @(Get-IntuneApps | Where-Object { $_ -isnot [string] })
    if ($script:vppReads -ne 2 -or $apps[-1].LatestAppId -ne 'reader') {
        throw 'VPP discovery repeated a request or suppressed an existing app.'
    }
    if ($failPage) {
        if ($apps.Count -ne 1 -or $script:unpublishedWarnings.Count -ne 1 -or
            $script:unpublishedWarnings[0] -notlike '*Apple VPP inventory*') {
            throw 'An incomplete VPP inventory was treated as authoritative.'
        }
    } elseif ($apps.Count -ne 3 -or $apps[0].IntuneVersion -ne 'Managed via VPP' -or
              $apps[1].IntuneVersion -ne 'Not in Intune' -or $script:unpublishedWarnings.Count) {
        throw 'VPP matching failed for a name with reserved characters.'
    }
}
