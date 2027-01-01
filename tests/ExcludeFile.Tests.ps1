$ErrorActionPreference = 'Stop'

# Runs the real script with Graph, catalog, and authentication calls replaced, so exclusions are
# checked from the parameter through to the exit code.
$root = Join-Path ([IO.Path]::GetTempPath()) "IntuneBrew-ExcludeFileTest-$([guid]::NewGuid().ToString('N'))"
$sourcePath = (Resolve-Path (Join-Path $PSScriptRoot '../IntuneBrew.ps1')).Path
$null = New-Item -ItemType Directory -Path (Join-Path $root 'CVE')
try {
    # Local CVE files keep the test offline. The malformed one causes a security hold.
    foreach ($key in @('good_app', 'bad_app', 'current_app', 'absent_app')) {
        Set-Content -LiteralPath (Join-Path $root "CVE/$key.json") -Value '{"vulnerabilities":[]}'
    }
    Set-Content -LiteralPath (Join-Path $root 'CVE/held_app.json') -Value 'malformed'
    Set-Content -LiteralPath (Join-Path $root 'config.json') -Value '{"authMethod":"ClientSecret","tenantId":"11111111-1111-1111-1111-111111111111","appId":"fixture","clientSecret":"fixture"}'

    $harness = @'
param([string]$Source, [string]$Installed, [string]$ExcludeText, [string]$Options)
Set-Location -LiteralPath $PSScriptRoot
$versions = @{ good_app = '1.0'; bad_app = '1.0'; held_app = '1.0'; current_app = '2.0' }
$installedKeys = $Installed -split ','
function Import-Module { }
function Connect-MgGraph { }
function Disconnect-MgGraph { }
function Get-MgContext { [pscustomobject]@{ TenantId = '11111111-1111-1111-1111-111111111111'; Scopes = @('DeviceManagementApps.ReadWrite.All', 'Group.Read.All', 'DeviceManagementConfiguration.ReadWrite.All') } }
function Invoke-RestMethod {
    param($Uri, $Method)
    if ($Uri.EndsWith('/supported_apps.json')) {
        $catalog = [ordered]@{}
        foreach ($key in 'good_app', 'bad_app', 'held_app', 'current_app', 'absent_app') { $catalog[$key] = "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/$key.json" }
        return [pscustomobject]$catalog
    }
    $key = [IO.Path]::GetFileNameWithoutExtension($Uri)
    [pscustomobject]@{ name = $key.Replace('_', ' '); version = '2.0'; url = "https://fixture.invalid/$key.pkg"; fileName = "$key.pkg"; bundleId = "fixture.$key" }
}
function Invoke-WebRequest { [pscustomobject]@{ StatusCode = 200 } }
function Invoke-MgGraphRequest {
    param($Uri, $Method, $Body)
    if ($Method -and $Method -ne 'Get') { throw "Unexpected Graph write: $Method $Uri" }
    $Uri = [Uri]::UnescapeDataString($Uri)
    $names = foreach ($key in $installedKeys) { $key.Replace('_', ' ') }
    if ($Uri -match "displayName eq '([^']+)'") { $wanted = $Matches[1]; $names = @($names | Where-Object { $_ -eq $wanted -and $Uri -notmatch 'macOsVppApp' }) }
    @{ value = @(foreach ($name in $names) { @{ id = $name; displayName = $name; primaryBundleVersion = $versions[$name.Replace(' ', '_')] } }) }
}
$arguments = @{ UpdateAll = $true; ConfigFile = 'config.json'; NonInteractive = $true; SecurityHoldLevel = 'High' }
if ($ExcludeText -ne 'NO_PARAMETER') {
    $file = "exclude-$PID.txt"
    if ($ExcludeText -eq 'EMPTY_PATH') { $file = '' }
    elseif ($ExcludeText -ne 'NO_FILE') { [IO.File]::WriteAllText((Join-Path $PWD $file), $ExcludeText.Replace('|', "`r`n")) }
    $arguments.ExcludeFile = $file
}
if ($Options -eq 'DryRun') { $arguments.DryRun = $true }
if ($Options -eq 'Upload') { $arguments.Remove('UpdateAll'); $arguments.Upload = 'good_app' }
$global:LASTEXITCODE = 0
& $Source @arguments
exit $LASTEXITCODE
'@
    $harnessPath = Join-Path $root 'harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness

    $bad = 'bad app [bad_app]: 1.0 -> 2.0 available - does not launch'
    $cases = @(
        # Without the parameter nothing changes.
        @{ Name = 'no parameter'; Installed = 'good_app,bad_app'; Text = 'NO_PARAMETER'; Options = 'DryRun'; ExitCode = 0
            Expected = @('2 available update(s)'); Forbidden = @('Excluded apps') }
        # Comments, blank lines, case, and whitespace are accepted.
        @{ Name = 'dry run'; Installed = 'good_app,bad_app'; Text = '# note||  BAD_APP   # does not launch|'; Options = 'DryRun'; ExitCode = 0
            Expected = @('1 available update(s), 0 held', '  good app', 'NOT updated (1)', $bad); Forbidden = @() }
        @{ Name = 'empty file'; Installed = 'good_app,bad_app'; Text = '# note'; Options = 'DryRun'; ExitCode = 0
            Expected = @('2 available update(s)'); Forbidden = @('Excluded apps') }
        # The real run attempts only the other app. It fails here because the fixture has no hash.
        @{ Name = 'update'; Installed = 'bad_app,good_app'; Text = 'bad_app # does not launch'; Options = ''; ExitCode = 1
            Expected = @('Processing: good app', '1 app uploads failed: good app', $bad); Forbidden = @('Processing: bad app') }
        @{ Name = 'only excluded updates'; Installed = 'bad_app,current_app'; Text = 'bad_app # does not launch'; Options = ''; ExitCode = 0
            Expected = @('All other apps are up-to-date', $bad); Forbidden = @('Processing:') }
        @{ Name = 'excluded and held'; Installed = 'bad_app,held_app'; Text = 'bad_app # does not launch'; Options = ''; ExitCode = 2
            Expected = @('HELD: held app', $bad); Forbidden = @('Processing:') }
        @{ Name = 'excluded hold'; Installed = 'held_app'; Text = 'held_app'; Options = 'DryRun'; ExitCode = 0
            Expected = @('0 available update(s), 0 held', 'held app [held_app]: 1.0 -> 2.0 available'); Forbidden = @('HELD: held app') }
        @{ Name = 'no pending version'; Installed = 'current_app'; Text = 'current_app|absent_app'; Options = ''; ExitCode = 0
            Expected = @('current app [current_app]: no newer version (2.0)', '[absent_app]: not found in Intune, check the key'); Forbidden = @('Processing:') }
        # Mistakes in the file must stop the run, not update an app the user meant to exclude.
        @{ Name = 'unknown key'; Installed = 'good_app,bad_app'; Text = 'bad_ap'; Options = ''; ExitCode = 1
            Expected = @('Unknown catalog key(s)', 'bad_ap'); Forbidden = @('Processing:') }
        @{ Name = 'missing file'; Installed = 'good_app'; Text = 'NO_FILE'; Options = ''; ExitCode = 1
            Expected = @('Exclude file not found'); Forbidden = @('Processing:') }
        @{ Name = 'empty path'; Installed = 'good_app'; Text = 'EMPTY_PATH'; Options = ''; ExitCode = 1
            Expected = @('Exclude file not found'); Forbidden = @('Processing:') }
        @{ Name = 'without UpdateAll'; Installed = 'good_app'; Text = 'bad_app'; Options = 'Upload'; ExitCode = 1
            Expected = @('ExcludeFile requires -UpdateAll'); Forbidden = @('Processing:') }
    )
    $failures = $cases | ForEach-Object -ThrottleLimit 4 -Parallel {
        $case = $_
        $output = (& pwsh -NoProfile -NonInteractive -OutputFormat Text -File $using:harnessPath -Source $using:sourcePath -Installed $case.Installed -ExcludeText $case.Text -Options $case.Options 2>&1 | Out-String)
        $code = $LASTEXITCODE
        $problems = @()
        if ($code -ne $case.ExitCode) { $problems += "exit code $code, expected $($case.ExitCode)" }
        foreach ($text in $case.Expected) { if (-not $output.Contains($text)) { $problems += "missing '$text'" } }
        foreach ($text in $case.Forbidden + 'Unexpected Graph write') { if ($output.Contains($text)) { $problems += "unexpected '$text'" } }
        if ($problems) { "$($case.Name): $($problems -join '; ')`n$output" }
    }
    if ($failures) { throw ($failures -join "`n`n") }

    # Uploads cannot complete offline, so check the endings of a successful run separately.
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$errors)
    $source = $ast.Extent.Text
    $reminder = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-ExcludedAppReminder' }, $true)
    $ending = $source.Substring($source.IndexOf('# Display summary if any apps were processed'))
    foreach ($held in @($false, $true)) {
        $heldApps = if ($held) { "@('held app')" } else { '@()' }
        Set-Content -LiteralPath (Join-Path $root 'ending.ps1') -Value @"
function Disconnect-MgGraph { }
function Test-NewerVersion { `$true }
`$script:assignmentWarnings = @(); `$uploadFailures = @(); `$updateSummaries = @(); `$heldApps = $heldApps
`$excludedApps = [ordered]@{ bad_app = 'does not launch' }; `$ExcludeFile = 'exclude.txt'
`$intuneAppVersions = @([pscustomobject]@{ FormattedName = 'bad app'; AppKey = 'bad_app'; IntuneVersion = '1.0'; GitHubVersion = '2.0' })
$($reminder.Extent.Text)
$ending
"@
        $output = (& pwsh -NoProfile -NonInteractive -OutputFormat Text -File (Join-Path $root 'ending.ps1') 2>&1 | Out-String)
        $expectedCode = if ($held) { 2 } else { 0 }
        if ($LASTEXITCODE -ne $expectedCode) { throw "Unexpected exit code after uploads: $LASTEXITCODE`n$output" }
        if (-not $output.TrimEnd().EndsWith('remove it from exclude.txt') -or -not $output.Contains($bad)) { throw "The run did not end with the reminder:`n$output" }
    }
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force
}
Write-Host 'Excluded apps are skipped, reported at the end of each run, and protected from file mistakes.'
