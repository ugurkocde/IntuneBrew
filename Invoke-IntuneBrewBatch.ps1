#requires -Version 7.0
<#
.SYNOPSIS
Deploy catalog apps to multiple tenants using isolated PowerShell processes.
.DESCRIPTION
The manifest contains names and paths to existing IntuneBrew authentication configurations.
Use -WhatIf to validate the plan without authenticating or deploying.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string]$TenantManifest,
    [string[]]$Upload,
    [switch]$UpdateAll,
    [ValidateRange(1, 10)][int]$ThrottleLimit = 3,
    [string]$SummaryPath = './intunebrew-batch-summary.json',
    [string]$IntuneBrewPath = (Join-Path $PSScriptRoot 'IntuneBrew.ps1'),
    [switch]$UseExistingIntuneApp,
    [switch]$PreserveAssignments,
    [ValidateRange(1, 86400)][int]$TenantTimeoutSeconds = 14400
)
$ErrorActionPreference = 'Stop'
if ([bool]$Upload -eq [bool]$UpdateAll) { throw 'Specify either -Upload or -UpdateAll.' }
$manifestPath = (Resolve-Path -LiteralPath $TenantManifest).Path
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$scriptPath = (Resolve-Path -LiteralPath $IntuneBrewPath).Path
$summaryFile = [IO.Path]::GetFullPath($SummaryPath)
$seenNames = @{}
$seenTenants = @{}
$plan = @($manifest.tenants | ForEach-Object {
    $name = [string]$_.name
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9 _.-]{0,79}$' -or $seenNames.ContainsKey($name)) {
        throw 'Each tenant needs a unique name (1-80 letters, numbers, spaces, dots, underscores or hyphens).'
    }
    $seenNames[$name] = $true
    if (-not $_.configFile) { throw "Missing configFile for $name." }
    $configPath = [string]$_.configFile
    if (-not [IO.Path]::IsPathRooted($configPath)) { $configPath = Join-Path (Split-Path $manifestPath) $configPath }
    $configPath = (Resolve-Path -LiteralPath $configPath).Path
    $auth = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $tenantId = [guid]::Empty
    if (-not [guid]::TryParse([string]$auth.tenantId, [ref]$tenantId) -or $tenantId -eq [guid]::Empty) {
        throw "A tenant GUID is required in the authentication configuration for $name."
    }
    if ($seenTenants.ContainsKey($tenantId.ToString())) { throw "Duplicate tenant configuration for $name." }
    $seenTenants[$tenantId.ToString()] = $true
    if (-not ($auth.appId -or $auth.clientId)) { throw "An appId or clientId is required for $name." }
    if (-not ($auth.clientSecret -or $auth.certificateThumbprint)) { throw "App-only authentication is required for $name." }
    [PSCustomObject]@{ Name = $name; ConfigFile = $configPath }
})
if (-not $plan.Count) { throw 'The manifest must contain at least one tenant.' }
$approved = @($plan | Where-Object { $PSCmdlet.ShouldProcess($_.Name, 'Deploy the selected IntuneBrew apps') })
if (-not $approved.Count) { return }
$runner = Join-Path $PSScriptRoot 'scripts/Invoke-IntuneBrewTenant.ps1'
$executable = (Get-Process -Id $PID).Path
$options = @{ NonInteractive = $true; UseExistingIntuneApp = [bool]$UseExistingIntuneApp; PreserveAssignments = [bool]$PreserveAssignments }
if ($UpdateAll) { $options.UpdateAll = $true } else { $options.Upload = @($Upload) }
$results = @($approved | ForEach-Object -Parallel {
    $tenant = $_
    $directory = Join-Path ([IO.Path]::GetTempPath()) ('IntuneBrewBatch-' + [guid]::NewGuid())
    $started = [DateTime]::UtcNow
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $timeout = $using:TenantTimeoutSeconds
    function Assert-TenantDeadline {
        if ($timer.Elapsed.TotalSeconds -ge $timeout) { throw [TimeoutException]::new('Tenant deployment timed out.') }
    }
    $exitCode = 1
    $assignmentWarning = $false
    $skippedApps = $false
    $process = $null
    try {
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        $invocation = Join-Path $directory 'invocation.json'
        $parameters = @{} + $using:options
        $parameters.ConfigFile = $tenant.ConfigFile
        @{ ScriptPath = $using:scriptPath; Parameters = $parameters; WorkingDirectory = $directory } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $invocation
        $start = [Diagnostics.ProcessStartInfo]::new($using:executable)
        $start.UseShellExecute = $false
        $folder = (Get-Location -PSProvider FileSystem).ProviderPath
        if ([IO.Directory]::Exists($folder)) { $start.WorkingDirectory = $folder }
        foreach ($argument in '-NoProfile', '-NonInteractive', '-File', $using:runner, '-InvocationPath', $invocation) {
            $start.ArgumentList.Add($argument)
        }
        # Undocumented workaround for shared startup profile crashes in parallel children
        # (PowerShell/PowerShell#26528, dotnet/runtime#121977). Disable multicore JIT only in the child.
        $start.Environment['DOTNET_MultiCoreJitMinNumCpus'] = '65535'
        $start.RedirectStandardOutput = $true
        $start.StandardOutputEncoding = [Console]::OutputEncoding
        $start.RedirectStandardError = $true
        $process = [Diagnostics.Process]::Start($start)
        # Drain both pipes concurrently without retaining private output. Poll so pipeline stop runs finally.
        $discard = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        while ($true) {
            Assert-TenantDeadline
            $read = $process.StandardOutput.ReadLineAsync()
            while (-not $read.Wait(100)) { Assert-TenantDeadline }
            $line = $read.Result
            if ($null -eq $line) { break }
            if ($line -like '*Completed with assignment warnings for *') { $assignmentWarning = $true }
            if ($line -like '*Skipped unresolved apps: *') { $skippedApps = $true }
        }
        while (-not $discard.Wait(100)) { Assert-TenantDeadline }
        while (-not $process.WaitForExit(100)) { Assert-TenantDeadline }
        $exitCode = $process.ExitCode
        # A child can exit zero before it even starts the runner.
        if ($exitCode -eq 0 -and -not [IO.File]::Exists((Join-Path $directory '.intunebrew-tenant-complete'))) {
            $exitCode = 1
        }
    }
    catch [TimeoutException] { $exitCode = 124; Write-Warning "$($tenant.Name) timed out. Check Intune before retrying." }
    catch { $exitCode = 1 }
    finally {
        if ($process) {
            try { if (-not $process.HasExited) { $process.Kill($true); $null = $process.WaitForExit(5000) } }
            catch [InvalidOperationException] {} # Exited between the check and Kill.
            finally { $process.Dispose() }
        }
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
    [PSCustomObject]@{
        Tenant = $tenant.Name
        Status = $(if ($exitCode -ne 0) { 'Failed' }
            elseif ($skippedApps) { 'Incomplete' }
            elseif ($assignmentWarning) { 'Assignment warning' }
            else { 'Succeeded' })
        SkippedApps = $skippedApps
        AssignmentWarning = $assignmentWarning
        ExitCode = $exitCode
        DurationSeconds = [math]::Round(([DateTime]::UtcNow - $started).TotalSeconds, 1)
    }
} -ThrottleLimit $ThrottleLimit)
$results = @($results | Sort-Object Tenant)
@{ schemaVersion = 1; completedAt = [DateTime]::UtcNow.ToString('o'); tenants = $results } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $summaryFile
$results | Format-Table Tenant, Status, ExitCode, DurationSeconds
foreach ($result in $results) {
    if ($result.SkippedApps) { Write-Warning "$($result.Tenant) skipped unresolved apps. Check discovery with this tenant's configuration." }
    if ($result.AssignmentWarning) { Write-Warning "$($result.Tenant) has assignment warnings. Check the assignments in Intune." }
}
if ($results.Status -contains 'Failed') {
    Write-Warning 'Some tenants failed. Re-run IntuneBrew with the affected configuration to inspect its diagnostics.'
    exit 1
}
