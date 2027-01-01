param([switch]$Child)

$env:PSModulePath = Join-Path $PSHOME 'Modules'
$ErrorActionPreference = 'Stop'
$completionMarker = 'AppNaming: 39 checks completed.'

# An exit in any extracted production code can bypass the child's assertions.
if (!$Child) {
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = [Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, '-Child') {
        $start.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        # Drain stdout while waiting. The child inherits stderr.
        $output = $process.StandardOutput.ReadToEndAsync()
        $timedOut = !$process.WaitForExit(60000)
        if ($timedOut) { $process.Kill($true) }
        $reader = [IO.StringReader]::new($output.GetAwaiter().GetResult())
        $lastLine = $null
        while ($null -ne ($line = $reader.ReadLine())) {
            Write-Host $line
            $lastLine = $line
        }
        if ($timedOut) { throw 'Naming checks exceeded 60 seconds.' }
        if ($process.ExitCode -ne 0) { throw "Naming checks exited with code $($process.ExitCode)." }
        if ($lastLine -cne $completionMarker) { throw 'Naming checks ended without the completion marker.' }
    }
    finally { $process.Dispose() }
    return
}

$tokens = $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        Invoke-Expression $statement.Extent.Text
    }
}
# Exercise the catalogue prefilter, version selection and upload loop without running authentication.
$selection = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and
    $n.GetCommandName() -eq 'Get-TenantMacAppNames' }, $true).Parent.Parent.Parent
$filter = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('$appsToUpload = $intuneAppVersions |') }
$loop = $ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.ForEachStatementAst] -and
    $_.Condition.Extent.Text -eq '$appsToUpload' -and $_.Body.Extent.Text.Contains('Get-AppFile') }
if (!$selection -or !$filter -or !$loop) { throw 'Missing deployment statements.' }
# Only the extracted selection may finish successfully with no matching apps.
# Rewrite actual exit statements, leaving strings and comments untouched.
$selectionText = $selection.Statements.Extent.Text -join "`n"
$selectionAst = [scriptblock]::Create($selectionText).Ast
$exits = $selectionAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)
foreach ($exit in ($exits | Sort-Object { $_.Extent.StartOffset } -Descending)) {
    if ($exit.Pipeline.Extent.Text -ne '0') { throw "Unexpected selection exit: $($exit.Extent.Text)" }
    $selectionText = $selectionText.Remove($exit.Extent.StartOffset, $exit.Extent.Text.Length).Insert(
        $exit.Extent.StartOffset, '$githubJsonUrls = @(); return')
}
$selectApps = [scriptblock]::Create($selectionText)
$filterApps = [scriptblock]::Create($filter.Extent.Text)
$deploy = [scriptblock]::Create($loop.Extent.Text)
$NonInteractive = $true
$supportedApps = [pscustomobject]@{ slack = 'https://example.invalid/slack.json' }
function Get-GitHubAppInfo {
    param($url)
    if ($url -eq 'file:///broken.json') {
        $manifest = @{ version='4.0'; fileName='wrong.dmg'; bundleId='different.app' }
        if ($null -ne $badName) { $manifest.name = $badName }
        return $manifest
    }
    if ($url -eq 'file:///second.json') { return @{ name='Zoom'; version='3.0'; fileName='test.dmg'; bundleId='example.zoom' } }
    @{ name=$catalogName; version='3.0'; fileName='test.dmg'; bundleId=$catalogBundle }
}
function Test-ValidUrl { $true }
function Get-AppCveInfo { @{ vulnerabilities=@() } }
function Get-CveUpdateImpact { @{ Held=$false } }
function Write-CveUpdateImpact {}
function Get-AppFile { New-Item $installer -ItemType File -Force | Out-Null; $installer }
function EncryptFile { New-Item "$installer.bin" -ItemType File -Force | Out-Null; @{} }
function Start-Sleep {}
function UploadFileToAzureStorage { $trace.requests += "Upload $($args[0])" }
function Remove-LocalAppFile {}
function Set-IntuneVersionDetection {}
function Add-IntuneAppLogo {
    param($appId,$appName,$appType,$localLogoPath)
    $trace.logo = $appName
    $trace.requests += "Logo $appId $appType [$appName] [$localLogoPath]"
}
function Get-IntuneAppAssignment { param($AppId) @{ source=$AppId } }
function Set-IntuneAppAssignment { param($NewAppId,$Assignments) $trace.copy = "$($Assignments[0].source)->$NewAppId"; $true }
function Remove-IntuneAppAssignment {}
# Compare JSON by value, independent of hashtable key order.
function Format-Body($value) {
    if ($value -is [System.Collections.IDictionary]) {
        $fields = foreach ($key in ($value.Keys | Sort-Object)) { "$key=$(Format-Body $value[$key])" }
        return '{' + ($fields -join ',') + '}'
    }
    if ($value -is [array]) { return '[' + (($value | ForEach-Object { Format-Body $_ }) -join ',') + ']' }
    return ConvertTo-Json -InputObject $value -Compress
}
function Assert-PlainRequests($requests) {
    $apps = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps'
    $filterValue = "(isof('microsoft.graph.macOSDmgApp') or isof('microsoft.graph.macOSPkgApp')) and displayName eq 'IT-Slack'"
    $versions = "$apps/exact/microsoft.graph.macOSDmgApp/contentVersions"
    $files = "$versions/test/files"
    $expectedRequests = @(
        "GET ${apps}?`$filter=$([uri]::EscapeDataString($filterValue))"
        "POST $versions {}"
        "POST $files " + '{@odata.type="#microsoft.graph.mobileAppContentFile",isDependency=false,name="test.dmg",size=0,sizeEncrypted=0}'
        "GET $files/test"
        'Upload https://example.invalid/storage'
        "POST $files/test/commit {fileEncryptionInfo={}}"
        "GET $files/test"
        "PATCH $apps/exact " + '{@odata.type="#microsoft.graph.macOSDmgApp",bundleId="example.test",committedContentVersion="test",description=null,displayName="IT-Slack",fileName="test.dmg",includedApps=[{@odata.type="#microsoft.graph.macOSIncludedApp",bundleId="example.test",bundleVersion="3.0"}],informationUrl=null,minimumSupportedOperatingSystem={@odata.type="#microsoft.graph.macOSMinimumOperatingSystem",v11_0=true},packageIdentifier="example.test",primaryBundleId="example.test",primaryBundleVersion="3.0",publisher=" Slack ",versionNumber="3.0"}'
        'Logo exact macOSDmgApp [IT-Slack] []'
    )
    if (($requests -join "`n") -cne ($expectedRequests -join "`n")) { throw "IT- request sequence changed:`n$($requests -join "`n")" }
}
function Connect-MgGraph { throw 'Unexpected Graph sign-in' }
function Get-MgContext { throw 'Unexpected Graph context lookup' }
function Disconnect-MgGraph {}
function Invoke-MgGraphRequest {
    param($Method,$Uri,$Body)
    $request = "$($Method.ToUpperInvariant()) $Uri"
    if ($Body) { $request += ' ' + (Format-Body ($Body | ConvertFrom-Json -AsHashtable)) }
    $trace.requests += $request
    if ($Method -eq 'GET' -and $Uri.Contains('/mobileApps?')) {
        if ($Uri.Contains('$select=')) { return @{ value=$records } }
        $encoded = $Uri.Split('=', 2)[1]
        $query = [uri]::UnescapeDataString($encoded)
        if ($encoded -cne [uri]::EscapeDataString($query)) { throw 'Unencoded filter' }
        if ($query -notmatch " and displayName eq '((?:''|[^'])*)'$") { throw "Expected one escaped name per request: $query" }
        $trace.filters += $query
        $requestedName = $Matches[1].Replace("''","'")
        return @{ value=@($records | Where-Object { $_.displayName -eq $requestedName -and $query.Contains($_.'@odata.type'.TrimStart('#')) }) }
    }
    if ($Method -eq 'POST' -and $Uri.EndsWith('/mobileApps')) {
        $trace.created += ($Body | ConvertFrom-Json).displayName
        return @{id='new'}
    }
    if ($Uri -match '/(contentVersions|files)$') { $trace.committed=$false; return @{id='test'} }
    if ($Uri.EndsWith('/commit')) { $trace.committed=$true; return }
    if ($Method -eq 'GET') { return @{azureStorageUri='https://example.invalid/storage'; uploadState=$(if ($trace.committed) {'commitFileSuccess'} else {'azureStorageUriRequestSuccess'})} }
    if ($Method -eq 'PATCH') {
        $trace.updated += $Uri.Split('/')[-1]
        $trace.patch = ($Body | ConvertFrom-Json).displayName
        $trace.patches += ,($Body | ConvertFrom-Json)
        return
    }
    throw "Unexpected request $Method $Uri"
}

$completedChecks = 0
$failures = @()
function Check($label, [scriptblock]$test) {
    try { & $test 6>$null; Write-Host "PASS $label" }
    catch { $script:failures += "$label - $_"; Write-Host "FAIL $label - $_" }
    $script:completedChecks++
}
foreach ($case in @(
    @('', '', 'Slack'), @('Corporate ', '', 'Corporate Slack'), @('', ' for Mac', 'Slack for Mac'),
    @('Corporate ', ' for Mac', 'Corporate Slack for Mac'), @(' IT  ', ' Prod ', 'IT  Slack Prod')
)) {
    Check "format [$($case[2])]" {
        $actual = Get-FormattedAppName ' Slack ' $case[0] $case[1]
        if ($actual -cne $case[2]) { throw "got [$actual]" }
    }
}

function Test-Deployment {
    param($records, [switch]$Special, [switch]$UpdateAll, [switch]$Copy, [switch]$Vpp, [switch]$Plain, [switch]$Invalid, [switch]$Collision,
        [switch]$Pair, [string]$catalogBundle='example.test')
    $trace = @{ filters=@(); created=@(); updated=@(); patches=@(); requests=@() }
    $catalogName = ' Slack '
    $AppNamePrefix = 'Corporate '
    $AppNameSuffix = ' for Mac'
    $expected = 'Corporate Slack for Mac'
    if ($Plain) { $AppNamePrefix='IT-'; $AppNameSuffix=''; $expected='IT-Slack' }
    if ($special) { $AppNamePrefix="[IT]+&' "; $catalogName=" O'Brien "; $expected="[IT]+&' O'Brien for Mac" }
    if ($Collision) { $AppNamePrefix='Open '; $AppNameSuffix=''; $catalogName='Lens'; $expected='Open Lens' }
    $githubJsonUrls = @($supportedApps.slack)
    if ($Pair) { $githubJsonUrls += 'file:///second.json' }
    if ($Invalid) {
        $NonInteractive = $false
        $ErrorActionPreference = 'Continue'
        $githubJsonUrls += 'file:///broken.json'
    }
    if ($UpdateAll) { . $selectApps }
    $messages = . { $intuneAppVersions = @(Get-IntuneApp) } 6>&1 | Out-String
    $ErrorActionPreference = 'Stop'
    if ($Invalid -and ($intuneAppVersions.Count -ne 1 -or $intuneAppVersions[0].Manifest.fileName -ne 'test.dmg' -or
        $messages -notmatch 'broken.json' -or $messages -notmatch 'name')) { throw 'Invalid second manifest was not refused with its location' }
    if ($Collision -and ($intuneAppVersions.IntuneAppId -or $messages -notmatch 'OpenLens.*bundle')) { throw 'Unverified OpenLens match' }
    . $filterApps
    if ($Vpp) {
        if ($intuneAppVersions.IntuneVersion -ne 'Managed via VPP' -or $appsToUpload) { throw 'VPP app was not skipped' }
        return
    }
    $updateExistingIntuneApp = !$Copy
    $copyAssignments = $Copy
    $sharedAssignmentSources = @{}
    $fetchedAssignments = @{}
    $uploadFailures = $updateSummaries = @()
    . $deploy
    if ($Pair) {
        if ($trace.updated -join ',' -ne 'old,exact' -or $null -ne $trace.patches[0].displayName -or
            $trace.patches[1].displayName -cne 'Corporate Zoom for Mac') { throw 'Incorrect displayName after fallback' }
        return
    }
    if ($Plain) { Assert-PlainRequests $trace.requests }
    $target = if (!$records -or $Copy -or $Collision) { 'new' } elseif ('exact' -in $records.id) { 'exact' } else { 'old' }
    if ($trace.updated -join ',' -ne $target -or $uploadFailures) { throw "expected PATCH $target, got [$($trace.updated)]" }
    if ($target -eq 'new') {
        if ($trace.created -join ',' -cne $expected -or $trace.patch -cne $expected) { throw "created [$($trace.created)]" }
    } elseif ($trace.created.Count) { throw 'Created a duplicate' }
    if ($target -eq 'exact' -and $trace.patch -cne $expected) { throw 'Exact update lost displayName' }
    if ($target -eq 'old' -and $null -ne $trace.patch) { throw 'Renamed existing app' }
    if ($Copy -and $trace.copy -ne 'old->new') { throw 'Wrong assignment source' }
    if ('unrelated' -notin $records.id -and 'old' -in $records.id -and [regex]::Matches($messages, [regex]::Escape(($records | Where-Object id -eq 'old')[0].displayName)).Count -ne 1) { throw 'Expected one legacy name notice' }
    if ($trace.logo -cne $expected) { throw "logo [$($trace.logo)]" }
    if ($trace.filters.Count -gt 4) { throw 'Too many lookups' }
    if ($Plain -and ($trace.filters.Count -ne 1 -or [regex]::Matches($trace.filters[0],'displayName eq').Count -ne 1)) { throw 'Redundant lookup' }
}
function Record($id,$name,$version='1.0',$type='macOSDmgApp') {
    $field = if ($type -eq 'macOsVppApp') { 'bundleId' } else { 'primaryBundleId' }
    [pscustomobject]@{ $field='EXAMPLE.Test'; id=$id; displayName=$name; primaryBundleVersion=$version; '@odata.type'="#microsoft.graph.$type" }
}
$fixture = New-Item -ItemType Directory -Path (Join-Path $PSScriptRoot ([guid]::NewGuid().ToString()))
$installer = Join-Path $fixture.FullName 'test.dmg'
$exact = Record exact 'Corporate Slack for Mac'
$old = Record old 'CorporateSlackfor Mac' '2.0'
try {
    foreach ($badName in @($null, 42, '  ')) {
        Check "invalid [$badName] after valid app, existing" { Test-Deployment @($old) -Invalid }
        Check "invalid [$badName] after valid app, assignments" { Test-Deployment @($old) -Invalid -Copy }
        foreach ($mode in 'NonInteractive','DryRun') {
            Check "invalid [$badName] in $mode" {
                $NonInteractive = $mode -eq 'NonInteractive'
                $DryRun = $mode -eq 'DryRun'
                $githubJsonUrls = @('file:///broken.json')
                try { Get-IntuneApp | Out-Null } catch {
                    if ($_ -match 'broken.json' -and $_ -match 'name') { return }
                    throw
                }
                throw 'Accepted invalid name'
            }
        }
    }
    foreach ($type in 'macOSDmgApp','macOsVppApp') {
        foreach ($identity in @('different.app',$null)) {
            Check "OpenLens $type bundle [$identity]" {
                $other = Record unrelated OpenLens '1.0' $type
                if ($type -eq 'macOsVppApp') { $other.bundleId = $identity } else { $other.primaryBundleId = $identity }
                Test-Deployment @($other) -Collision
            }
        }
    }
    Check 'escaped squeezed name' { Test-Deployment -Special @((Record old "[IT]+&'O'Brienfor Mac")) }
    Check 'UpdateAll exact' { Test-Deployment @($exact) -UpdateAll }
    Check 'UpdateAll squeezed' { Test-Deployment @($old) -UpdateAll }
    Check 'UpdateAll both, newer squeezed' { Test-Deployment @($old,$exact) -UpdateAll }
    Check 'UseExisting exact' { Test-Deployment @($exact) }
    Check 'UseExisting squeezed' { Test-Deployment @($old) }
    Check 'copy assignments' { Test-Deployment @($old) -Copy }
    Check 'missing app' { Test-Deployment @() }
    Check 'literal prefix and apostrophes' { Test-Deployment -Special @((Record exact "[IT]+&' O'Brien for Mac")) }
    foreach ($tenantName in 'IT-Slack for Mac','it-Slack FOR MAC') {
        Check "UpdateAll skips case mismatch [$tenantName]" {
            $AppNamePrefix = 'it-'
            $AppNameSuffix = ' for Mac'
            $records = @((Record exact $tenantName))
            $trace = @{ requests=@() }
            $githubJsonUrls = @('selection did not finish')
            . $selectApps
            if ($githubJsonUrls.Count) { throw 'Case mismatch selected for upload' }
        }
    }
    Check 'verified fallback beats newer unrelated record' {
        $other = Record unrelated $old.displayName '2.5'
        $other.primaryBundleId = 'different.app'
        Test-Deployment @($other,$old)
    }
    Check 'exact update after fallback' { Test-Deployment @($old,(Record exact 'Corporate Zoom for Mac')) -Pair }
    Check 'both bundle IDs empty' {
        $other = Record unrelated OpenLens
        $other.primaryBundleId = ''
        $other | Add-Member -NotePropertyName bundleId -NotePropertyValue ''
        Test-Deployment @($other) -Collision -catalogBundle ''
    }
    Check 'no separator' { Test-Deployment @((Record exact 'IT-Slack')) -Plain }
    Check 'VPP fallback' { Test-Deployment @((Record old $old.displayName '1.0' macOsVppApp)) -Vpp }
    Check 'VPP before legacy installer' { Test-Deployment @($old,(Record exact $exact.displayName '1.0' macOsVppApp)) -Vpp }
    Check 'VPP' { Test-Deployment @((Record exact $exact.displayName '1.0' macOsVppApp)) -Vpp }
} finally { Remove-Item $fixture.FullName -Recurse -Force }
if ($completedChecks -ne 39) { throw "Expected 39 naming checks, completed $completedChecks." }
if ($failures.Count) { throw "$($failures.Count) naming checks failed." }
Write-Host $completionMarker
