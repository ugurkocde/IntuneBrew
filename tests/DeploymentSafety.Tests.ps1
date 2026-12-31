$ErrorActionPreference = 'Stop'
function Import-FixtureFunctions($file, $names) {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$file"), [ref]$null, [ref]$null)
    foreach ($node in $ast.EndBlock.Statements) {
        if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -in $names) {
            . ([scriptblock]::Create($node.Extent.Text))
        }
    }
}

# No Graph module or network access. Run both production pollers against the same transitions.
function Start-Sleep {}
function Invoke-MgGraphRequest {
    param($Method, $Uri)
    if ($Method -ne 'GET') { throw 'Unexpected write' }
    $script:reads++
    if ($script:reads -gt 90) { throw 'Exceeded polling budget' }
    if ($scenario -eq 'unavailable') { throw 'Read unavailable' }
    if ($scenario -in 'slowCommit','extendedCommit') {
        $finish = if ($scenario -eq 'slowCommit') { 36 } else { 75 }
        if ($script:reads -eq $finish) { return @{ uploadState='commitFileSuccess'; isCommitted=$true } }
        return @{ uploadState='commitFilePending'; isCommitted=$false }
    }
    if ($scenario -eq 'delayed') {
        if ($script:reads -eq 1) { return @{ publishingState='processing'; committedContentVersion='42' } }
        if ($script:reads -eq 2) { return @{ publishingState='published'; committedContentVersion='41' } }
        return @{ publishingState='published'; committedContentVersion='42' }
    }
    return @{ uploadState=$scenario; publishingState=$scenario; committedContentVersion='41' }
}
foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
    . Import-FixtureFunctions $file @('Wait-IntuneUpload')
    foreach ($stage in 'Publication','Storage','Commit') {
        $states = switch ($stage) {
            Publication { 'delayed','published','processing','failed','unavailable' }
            Storage { 'azureStorageUriRequestFailed','azureStorageUriRequestTimedOut','azureStorageUriRequestPending','error' }
            Commit { 'commitFileTimedOut','commitFilePending','error','unknown','slowCommit','extendedCommit' }
        }
        foreach ($scenario in $states) {
            $script:reads = 0
            $message = ''
            try { $result = Wait-IntuneUpload fixture $stage -ExpectedVersion 42 }
            catch { $message = $_.Exception.Message }
            if ($scenario -eq 'delayed') {
                if ($message -or $script:reads -ne 3) { throw 'Published the wrong content.' }
            } elseif ($scenario -in 'slowCommit','extendedCommit') {
                $expected = if ($scenario -eq 'slowCommit') { 36 } else { 75 }
                if ($message -or !$result.isCommitted -or $script:reads -ne $expected) { throw "Early commit timeout $file $scenario" }
            } elseif ($message -notmatch "$stage unresolved" -or
                ($scenario -eq 'commitFilePending' -and $script:reads -ne 90) -or
                ($scenario -eq 'unknown' -and $script:reads -ne 60) -or
                ($scenario -ne 'commitFilePending' -and $script:reads -gt 60) -or
                ($scenario -match 'failed|timedout|error' -and $script:reads -ne 1)) { throw "$file $stage $scenario $message" }
        }
    }
}

$names = 'Get-IntuneApp','Get-FormattedAppName','Select-LatestAppRecord','Convert-VersionToSortable',
    'ConvertTo-UnraidRevisionVersion','ConvertTo-NumericBundleVersion','Compare-NumericBundleVersion','Compare-VersionSegments','Test-NewerVersion'
. Import-FixtureFunctions 'IntuneBrew.ps1' $names
function Get-AppCveInfo { @{ vulnerabilities=@() } }
function Get-CveUpdateImpact { @{ Held=$false } }
function Write-CveUpdateImpact {}
function Test-ValidUrl { $true }
function Get-IntuneAppCollection { @{ value=$inventoryFixture } }
function Get-GitHubAppInfo { $manifestFixture[$args[0]] }
$manifestFixture = @{ flux=@{ name='f.lux'; bundleId='org.herf.Flux'; version='42.5' } }
$supportedApps = [pscustomobject]@{ flux='flux' }
$githubJsonUrls = @('flux')
$UpdateAll = $NonInteractive = $true
$old = @{ displayName='Flux'; primaryBundleId='org.herf.Flux'; primaryBundleVersion='41'; publishingState='published'; isAssigned=$true; id='old' }
$new = $old.Clone()
$new.displayName = 'Company Flux'
$new.primaryBundleVersion = '42'
$new.id = 'new'
$new.isAssigned = $false
foreach ($version in 'unknown','0.0.0','42.5') {
    $other = $new.Clone()
    $other.primaryBundleVersion = $version
    $other.id = 'other'
    if ($version -eq '42.5') { $other.publishingState = 'notPublished' }
    foreach ($inventoryFixture in @($other,$old,$new),@($new,$old,$other)) {
        $row = Get-IntuneApp 6>$null
        if ($row.LatestAppId -ne 'new' -or $row.IntuneAppId -ne 'old' -or $row.IntuneVersion -ne '42' -or
            $row.DraftBlocked -ne ($version -eq '42.5')) { throw "Incorrect selection for $version" }
    }
}
$inventoryFixture = @($old,$new)
$new.isAssigned = $true
$row = Get-IntuneApp 6>$null
if (!$row.AmbiguousAssignments -or $row.IntuneAppId) { throw 'Ambiguous assignment source' }
$new.isAssigned = $old.isAssigned = $false
$row = Get-IntuneApp 6>$null
if ($row.IntuneAppId -or $row.AmbiguousAssignments) { throw 'Unexpected assignment source' }
$old.publishingState = 'processing'
$inventoryFixture = @($old)
if (@(Get-IntuneApp 6>$null).Count) { throw 'Processing-only app dispatched' }

$manifestFixture = @{
    standard = @{ name='Mozilla Firefox'; bundleId='org.mozilla.firefox'; version='162.0.2' }
    esr = @{ name='Mozilla Firefox ESR'; bundleId='org.mozilla.firefox'; version='153.9.0' }
}
$supportedApps = [pscustomobject]@{ standard='standard'; esr='esr' }
. Import-FixtureFunctions 'IntuneBrew_Runbook.ps1' @('Get-IntuneApps','New-RunbookAppCandidate','Is-NewerVersion')
function Write-Log { param($Message,$Type) if ($Type -eq 'Error') { throw $Message } }
function Get-RunbookCveAssessment { @{ Held=$false } }
function Is-ValidUrl { $true }
function Get-AllMacOsApps { $inventoryFixture }
function Get-IntuneAppCollection {
    param($Uri,$Filter)
    if ($Filter) { return @{ value=$inventoryFixture } }
    return @{ value=@($inventoryFixture | Where-Object displayName -eq $appName) }
}
function Invoke-MgGraphRequest { @{ value=@() } }
foreach ($githubJsonUrls in @('standard','esr'),@('esr','standard')) {
    foreach ($scenario in 'current','older','renamed','both') {
        $script:unpublishedWarnings = @()
        $esr = @{ displayName='Mozilla Firefox ESR'; primaryBundleId='org.mozilla.firefox'; primaryBundleVersion='153.9.0'; publishingState='published'; id='esr'; isAssigned=$true }
        $inventoryFixture = @($esr)
        if ($scenario -eq 'renamed') { $esr.displayName = 'Company Firefox ESR' }
        if ($scenario -eq 'older') { $esr.primaryBundleVersion = '153.0' }
        if ($scenario -eq 'both') {
            $stable = $esr.Clone()
            $stable.displayName = 'Mozilla Firefox'
            $stable.id = 'stable'
            $inventoryFixture += $stable
        }
        foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
            $rows = @(& $lookup 6>$null | Where-Object IntuneAppId)
            $ids = @($rows | Where-Object { Is-NewerVersion $_.GitHubVersion $_.IntuneVersion } | ForEach-Object IntuneAppId)
            $expected = switch ($scenario) { older { 'esr' } both { 'stable' } default { '' } }
            if (($ids -join ',') -ne $expected -or ($scenario -eq 'renamed' -and !$script:unpublishedWarnings.Count)) {
                throw "$lookup $scenario selected '$ids'"
            }
        }
    }
}
Write-Host 'Publication, storage, commit, version, assignment and channel checks passed.'
