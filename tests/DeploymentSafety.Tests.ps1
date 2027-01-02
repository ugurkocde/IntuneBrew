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
    if ($scenario -eq 'lastRetryPending' -and $Method -eq 'POST' -and $Uri -eq 'fixture/commit') {
        if (++$script:retries -gt 10) { throw 'Exceeded commit retry budget' }
        return
    }
    if ($Method -ne 'GET') { throw 'Unexpected write' }
    $script:reads++
    if ($script:reads -gt 90) { throw 'Exceeded polling budget' }
    if ($scenario -eq 'lastRetryPending') {
        if ($script:reads -le 10) { return @{ uploadState='commitFileFailed'; isCommitted=$false } }
        if ($script:reads -eq 11) { return @{ uploadState='commitFilePending'; isCommitted=$false } }
        return @{ uploadState='commitFileSuccess'; isCommitted=$true }
    }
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
            Commit { 'commitFileTimedOut','commitFilePending','error','unknown','slowCommit','extendedCommit','lastRetryPending' }
        }
        foreach ($scenario in $states) {
            $script:reads = $script:retries = 0
            $message = ''
            try { $result = Wait-IntuneUpload fixture $stage -ExpectedVersion 42 }
            catch { $message = $_.Exception.Message }
            if ($scenario -eq 'delayed') {
                if ($message -or $script:reads -ne 3) { throw 'Published the wrong content.' }
            } elseif ($scenario -eq 'lastRetryPending') {
                if ($message -or !$result.isCommitted -or $script:reads -ne 12 -or $script:retries -ne 10) {
                    throw "Failed to verify the last accepted retry in $file"
                }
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

$names = 'Get-AssignedVersionWarning','Get-AssignmentFailure','Get-IntuneAppAssignment',
    'Get-AppNameKey', 'Get-FormerBundleOwner','Get-IntuneApp','Get-FormattedAppName','Select-LatestAppRecord','Convert-VersionToSortable',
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
$old = @{ displayName='f.lux'; primaryBundleId='org.herf.Flux'; primaryBundleVersion='41'; publishingState='published'; isAssigned=$true; id='old' }
$new = $old.Clone()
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

$CopyAssignments = $true
function Get-IntuneAppAssignment { param($AppId) if ($AppId -eq 'assigned') { @{ id='group' } } }
function Get-IntuneAppAssignments { param($AppId) Get-IntuneAppAssignment -AppId $AppId }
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

# Exercise the shipped product names, including the former ID of Copilot for Xcode.
$manifestFixture = @{}
foreach ($key in 'copilot_for_xcode','github_copilot_for_xcode','mozilla_firefox','mozilla_firefox_esr') {
    $manifestFixture[$key] = Get-Content (Join-Path $PSScriptRoot "../Apps/$key.json") -Raw | ConvertFrom-Json -AsHashtable
}
$legacy = 'com.github.CopilotForXcode'
foreach ($githubJsonUrls in @('copilot_for_xcode','github_copilot_for_xcode'),@('github_copilot_for_xcode','copilot_for_xcode')) {
    $supportedApps = [pscustomobject]@{ first=$githubJsonUrls[0]; second=$githubJsonUrls[1] }
    foreach ($scenario in 'legacy','renamedLegacy','conflictingName','exact','uniqueRename') {
        $entry = @{ id='source'; displayName='Copilot for Xcode'; primaryBundleId=$legacy
            primaryBundleVersion='0.1'; isAssigned=$true; publishingState='published' }
        $expected = ''
        switch ($scenario) {
            renamedLegacy { $entry.displayName = 'Company extension' }
            conflictingName {
                $entry.displayName = 'GitHub Copilot for Xcode'
                $entry.primaryBundleId = $manifestFixture.copilot_for_xcode.bundleId
            }
            exact { $entry.displayName = $expected = 'GitHub Copilot for Xcode' }
            uniqueRename {
                $entry.displayName = 'Company extension'
                $entry.primaryBundleId = $manifestFixture.copilot_for_xcode.bundleId
                $expected = 'Copilot for Xcode'
            }
        }
        $inventoryFixture = @($entry)
        foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
            $script:unpublishedWarnings = @()
            if ($scenario -eq 'uniqueRename' -and $lookup -eq 'Get-IntuneApp') { $expected = '' }
            $rows = @(& $lookup 6>$null | Where-Object { $_.IntuneVersion -ne 'Not in Intune' })
            if (($rows.Name -join ',') -ne $expected -or ($expected -and
                ($rows[0].LatestAppId -ne 'source' -or $rows[0].IntuneAppId -ne 'source'))) {
                throw "$lookup $scenario selected '$($rows.Name)'"
            }
        }
    }
}

foreach ($githubJsonUrls in @('mozilla_firefox','mozilla_firefox_esr'),@('mozilla_firefox_esr','mozilla_firefox')) {
    $supportedApps = [pscustomobject]@{ first=$githubJsonUrls[0]; second=$githubJsonUrls[1] }
    $esrOld = @{ displayName='Mozilla Firefox ESR'; primaryBundleId='org.mozilla.firefox'
        primaryBundleVersion='152'; publishingState='published'; id='assigned'; isAssigned=$false }
    $esrNew = $esrOld.Clone()
    $esrNew.primaryBundleVersion = '153'
    # The assignment collection has already moved but the inventory still points here.
    $esrNew.isAssigned = $true
    $esrNew.id = 'latest'
    foreach ($inventoryFixture in @($esrOld,$esrNew),@($esrNew,$esrOld)) {
        foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
            $rows = @(& $lookup 6>$null | Where-Object LatestAppId)
            if ($rows.Count -ne 1 -or $rows[0].Name -ne 'Mozilla Firefox ESR' -or
                $rows[0].IntuneVersion -ne '153' -or $rows[0].LatestAppId -ne 'latest' -or
                $rows[0].IntuneAppId -ne 'assigned') { throw "$lookup selected the wrong ESR copy" }
        }
    }
}
Write-Host 'Publication, storage, commit, version, assignment and channel checks passed.'

$manifestFixture = @{ reader=@{ name='Adobe Acrobat Reader'; bundleId='com.adobe.Reader'; version='26.3' } }
$supportedApps = [pscustomobject]@{ reader='reader' }
$githubJsonUrls = @('reader')
$reader = @{ displayName='Adobe Acrobat Reader'; primaryBundleId='com.adobe.Reader'; primaryBundleVersion='26.2'
    publishingState='published'; isAssigned=$true; id='reader' }
$helper = $reader.Clone()
$helper.id = 'helper'
$helper.primaryBundleId = 'com.adobe.helper'
$draft = $reader.Clone()
$draft.id = 'draft'
$draft.primaryBundleVersion = '26.3'
$draft.publishingState = 'processing'
foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
    foreach ($helperVersion in '26.1','99') {
        $helper.primaryBundleVersion = $helperVersion
        foreach ($inventoryFixture in @($helper,$reader),@($reader,$helper)) {
            $rows = @(& $lookup 6>$null)
            if ($rows.Count -ne 1 -or $rows[0].LatestAppId -ne 'reader' -or $rows[0].IntuneAppId -ne 'reader' -or
                $rows[0].IntuneVersion -ne '26.2' -or $rows[0].GitHubVersion -ne '26.3') { throw "$lookup mixed Reader identities" }
        }
    }
    foreach ($inventoryFixture in @($helper),@($helper,$draft),@($helper,$reader,$draft)) {
        if (@(& $lookup 6>$null | Where-Object { !$_.DraftBlocked }).Count) { throw "$lookup unsafe Reader selection" }
    }
}
$inventoryFixture = @($reader)
$supportedApps = [pscustomobject]@{ reader='reader'; missing='missing' }
foreach ($githubJsonUrls in @('reader','missing'),@('missing','reader')) {
    $reader.displayName = 'Adobe Acrobat Reader'
    if ((Get-IntuneApp 6>$null).LatestAppId -ne 'reader' -or !($script:unresolvedApps -match 'missing')) {
        throw 'Partial catalog lost an exact match or skip'
    }
    $reader.displayName = 'Company Reader'
    if (@(Get-IntuneApp 6>$null).Count) { throw 'Partial catalog allowed a rename' }
}
$UpdateAll = $false
$githubJsonUrls = @('missing')
try { Get-IntuneApp 6>$null; throw 'Missing request succeeded' }
catch { if ($_ -notmatch 'metadata is unavailable') { throw } }

$UpdateAll = $true
$githubJsonUrls = @('reader')
$supportedApps = [pscustomobject]@{ reader='reader' }
foreach ($bundle in 'org.mozilla.firefox','com.microsoft.autoupdate2','com.ableton.live','org.qgis.qgis3') {
    $reader.primaryBundleId = $manifestFixture.reader.bundleId = $bundle
    foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
        if (@(& $lookup 6>$null | Where-Object LatestAppId).Count) { throw "$lookup accepted historical rename $bundle" }
    }
}
Write-Host 'Corrected identities, historical collisions and incomplete catalogs passed.'


# Both the outer loop and the lazy channel index must honor the same deadline.
$githubJsonUrls = @('reader','cached','late')
$supportedApps = [pscustomobject]@{ reader='reader'; cached='cached'; late='late' }
$manifestFixture = @{
    reader=@{ name='Reader'; version='2'; bundleId='test.reader' }
    cached=@{ name='Cached'; version='2'; bundleId='test.cached' }
    late=@{ name='Late'; version='2'; bundleId='test.late' }
}
$cached = @{ displayName='Cached'; primaryBundleId='test.cached'; primaryBundleVersion='1'
    publishingState='published'; isAssigned=$true; id='cached' }
$reader = $cached.Clone()
$reader.primaryBundleId='test.reader'
$reader.id='reader'
$inventoryFixture = @($reader,$cached)
function Get-GitHubAppInfo {
    $script:reads += $args[0]
    if ($args[0] -eq 'cached') { $clock.Elapsed = [TimeSpan]::FromMinutes(15) }
    $manifestFixture[$args[0]]
}
foreach ($display in 'Reader','Company Reader') {
    $reader.displayName=$display
    $clock = @{ Elapsed = [TimeSpan]::FromMinutes(14) }
    $script:reads = @()
    $rows = @(Get-IntuneApp -CatalogTimer $clock 6>$null)
    $expected = if ($display -eq 'Reader') { 'reader,cached' } else { 'cached' }
    if (($script:reads -join ',') -ne 'reader,cached' -or ($rows.LatestAppId -join ',') -ne $expected -or
        @($script:unresolvedApps -match '15 minutes').Count -ne 1) {
        throw "Unexpected timed discovery for $display"
    }
}

# Compare the actual assignment source and the latest publication using one
# security dataset, even when Graph's cached isAssigned flags are reversed.
. Import-FixtureFunctions 'IntuneBrew.ps1' @('Get-CveComparableVersion','Test-CveVersionAffected','Get-CveUpdateImpact','Write-CveUpdateImpact')
. Import-FixtureFunctions 'IntuneBrew_Runbook.ps1' @('Get-RunbookCveAssessment','ConvertTo-CveDataset')
$url = 'https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/fixture.json'
$githubJsonUrls = @($url)
$supportedApps = [pscustomobject]@{ fixture=$url }
function Get-GitHubAppInfo { @{ name='Fixture'; version='3'; bundleId='test.fixture' } }
function Get-AppCveInfo { @{ vulnerabilities=@($vulnerability) } }
function Invoke-CveDataRequest {
    $script:feedReads++
    $body = @{schema_version=1; app_key='fixture'; source_sha256=('a'*64); vulnerabilities=@($vulnerability)}
    @{ StatusCode=200; Content=($body | ConvertTo-Json -Depth 6) }
}
$source = @{ id='assigned'; displayName='Fixture'; primaryBundleId='test.fixture'; publishingState='published'; isAssigned=$false }
$latest = @{ id='latest'; displayName='Fixture'; primaryBundleId='test.fixture'; publishingState='published'; primaryBundleVersion='2.0'; isAssigned=$true }
foreach ($lookup in 'Get-IntuneApps','Get-IntuneApp') {
    foreach ($inventoryFixture in @($source,$latest),@($latest,$source)) {
        foreach ($mode in 'copy','preserve','prompt','dry','override','noCopy','inPlace','unknown','disabled','critical','latestHold') {
            if ($lookup -eq 'Get-IntuneApps' -and $mode -in 'preserve','prompt','dry') { continue }
            $source.primaryBundleVersion = if ($mode -eq 'unknown') { 'unknown' } else { '1.0' }
            $CopyAssignments = $mode -notin 'noCopy','preserve','prompt'
            $PreserveAssignments = $mode -eq 'preserve'
            $UpdateAll = $NonInteractive = $mode -ne 'prompt'
            $DryRun = $mode -eq 'dry'
            $UseExistingIntuneApp = $mode -eq 'inPlace'
            $IgnoreSecurityHold = $mode -eq 'override'
            $SecurityHoldLevel = switch ($mode) { disabled { 'None' } critical { 'Critical' } default { 'High' } }
            $vulnerability = @{ cve_id='CVE-2026-1234'; severity='HIGH'; affected_version_start='2'; affected_version_start_type='including' }
            if ($mode -eq 'latestHold') { $vulnerability.affected_version_start = '3' }
            $script:feedReads = 0
            $rows = @(& $lookup 6>$null)
            $shouldHold = $mode -in 'copy','preserve','prompt','dry','unknown','latestHold'
            if ($rows.Count -ne 1 -or $rows[0].LatestAppId -ne 'latest' -or $rows[0].SecurityHeld -ne $shouldHold -or
                ($shouldHold -and $rows[0].IntuneAppId -ne 'assigned') -or $script:feedReads -gt 1) {
                throw "$lookup failed security gate for $mode"
            }
        }
        $UseExistingIntuneApp = $true
        foreach ($sourceVersion in '2.0','2.0.0','2','unknown','0.0.0','2.0-rc.1','v9.0') {
            $source.primaryBundleVersion = $sourceVersion
            $script:unpublishedWarnings = $script:unresolvedApps = @()
            if (@(& $lookup 6>$null).Count -or !($script:unpublishedWarnings.Count + $script:unresolvedApps.Count)) {
                throw "$lookup accepted ambiguous in-place source $sourceVersion"
            }
        }
    }
}
Write-Host 'Assignment security holds and unique in-place selection passed.'
