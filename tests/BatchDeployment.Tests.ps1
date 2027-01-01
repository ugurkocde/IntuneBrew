$ErrorActionPreference = 'Stop'
$batch = (Resolve-Path (Join-Path $PSScriptRoot '../Invoke-IntuneBrewBatch.ps1')).Path
$root = Join-Path ([IO.Path]::GetTempPath()) ('batch test ' + [guid]::NewGuid())
[IO.Directory]::CreateDirectory($root) | Out-Null
$previousJitMinimum = $env:DOTNET_MultiCoreJitMinNumCpus
try {
    # Protect the test drivers themselves before they start PowerShell.
    $env:DOTNET_MultiCoreJitMinNumCpus = '65535'
    $stub = Join-Path $root 'deployment stub.ps1'
    @'
param($ConfigFile, $Upload, [switch]$NonInteractive, [switch]$UpdateAll, [switch]$UseExistingIntuneApp, [switch]$PreserveAssignments)
$trace = "$ConfigFile.trace"
function Trace-Step($message) { [IO.File]::AppendAllText($trace, "$message`n") }
try {
    Trace-Step 'started'
    if ($env:DOTNET_MultiCoreJitMinNumCpus -cne '65535') { throw 'Missing child startup workaround.' }
    if (-not $NonInteractive -or (!$UpdateAll -and $Upload.Count -ne 2)) { Trace-Step 'invalid arguments, exit 4'; exit 4 }
    if ((Split-Path (Get-Location) -Leaf) -notlike 'IntuneBrewBatch-*') { Trace-Step 'invalid directory, exit 5'; exit 5 }
    $config = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    Trace-Step 'config read'
    if ($config.waitFor) {
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not [IO.File]::Exists($config.waitFor)) {
            if ([DateTime]::UtcNow -gt $deadline) { throw 'Batches did not overlap.' }
            Start-Sleep -Milliseconds 20
        }
    }
    if ($config.stopEarly) {
        Trace-Step 'early process exit 0'
        [Environment]::Exit(0)
    }
    # An exclusive marker proves tenants do not share a working directory.
    [IO.File]::Open('exclusive.lock', [IO.FileMode]::CreateNew).Dispose()
    Trace-Step 'lock created'
    Start-Sleep -Milliseconds 100
    Write-Output 'sensitive child output must not be aggregated'
    if ($UpdateAll) {
        Write-Warning 'Skipped unresolved apps: sensitive child details.'
    }
    if ($ConfigFile -like '*tenant 3.json') {
        [Console]::Out.WriteLine('sensitive child' * 65536)
        [Console]::Error.WriteLine('sensitive child' * 65536)
        Write-Warning 'Completed with assignment warnings for sensitive child data. Check assignments in Intune.'
        Trace-Step 'warning written'
    }
    Trace-Step "exit $($config.testExitCode)"
    exit $config.testExitCode
}
catch {
    Trace-Step "error: $($_.Exception.Message), exit 1"
    throw
}
'@ | Set-Content $stub
    $tenants = @(1..3 | ForEach-Object {
        $path = Join-Path $root "tenant $_.json"
        @{ tenantId = [guid]::NewGuid().ToString(); appId = [guid]::NewGuid().ToString(); clientSecret = 'test-only'; testExitCode = $(if ($_ -eq 2) { 7 } else { 0 }) } | ConvertTo-Json | Set-Content $path
        @{ name = "Tenant $_"; configFile = "tenant $_.json" }
    })
    $manifest = Join-Path $root 'tenants.json'
    @{ tenants = $tenants } | ConvertTo-Json -Depth 4 | Set-Content $manifest
    # Use a driver to preserve array parameters across the process boundary.
    $driver = Join-Path $root 'driver.ps1'
    @'
param($Batch, $Manifest, $Stub, $Summary, [switch]$PlanOnly, [switch]$Unset, $Overlap)
$expected = if ($Unset) { $null } else { '17' }
$env:DOTNET_MultiCoreJitMinNumCpus = $expected
$manifests = @($Manifest)
if ($Overlap) { $manifests += $Overlap }
$job = $manifests | ForEach-Object -Parallel {
    $file = if ($_ -eq $using:Manifest) { $using:Summary } else { "$using:Summary.extra" }
    if ($using:Unset) { Set-Location Env: }
    if ($IsWindows -and $_ -eq $using:Overlap) { Set-Location HKCU:\ }
    $global:LASTEXITCODE = 0
    & $using:Batch -TenantManifest $_ -IntuneBrewPath $using:Stub -Upload @('one', 'two') -SummaryPath $file -ThrottleLimit 2 -WhatIf:$using:PlanOnly | Out-String | Write-Host
    $LASTEXITCODE
} -AsJob
$changed = $false
$timer = [Diagnostics.Stopwatch]::StartNew()
while ($job.State -in 'NotStarted', 'Running') {
    if ($timer.Elapsed.TotalSeconds -ge 60) {
        $job | Stop-Job
        Write-Output 'Batch exceeded the 60-second timeout.'
        exit 97
    }
    if ($env:DOTNET_MultiCoreJitMinNumCpus -cne $expected) { $changed = $true }
    Start-Sleep -Milliseconds 10
}
$codes = @($job | Receive-Job)
if ($changed -or $env:DOTNET_MultiCoreJitMinNumCpus -cne $expected) {
    Write-Output 'Batch changed the driver environment.'
    exit 98
}
if ($job.State -ne 'Completed' -or $codes.Count -ne $manifests.Count) { exit 99 }
exit ($codes | Measure-Object -Maximum).Maximum
'@ | Set-Content $driver
    function Invoke-TestDriver($phase, [switch]$PlanOnly, [switch]$Unset, $Overlap) {
        # Keep a previous deployment's results out of the current failure report.
        $script:phase = $phase
        $script:summary = Join-Path $root "$phase.json"
        Get-ChildItem -LiteralPath $root -Filter '*.trace' | Remove-Item
        $arguments = if ($Overlap) { @('-Overlap', $Overlap) }
        $script:output = & (Get-Process -Id $PID).Path -NoProfile -File $driver $batch $manifest $stub $summary -PlanOnly:$PlanOnly -Unset:$Unset @arguments 2>&1 | Out-String
        $script:driverExit = $LASTEXITCODE
        if ($driverExit -eq 97) { throw 'Batch driver timed out.' }
    }
    Invoke-TestDriver 'dry run' -PlanOnly
    if ($driverExit -ne 0 -or (Test-Path $summary)) { throw 'WhatIf performed a deployment.' }
    Invoke-TestDriver 'partial batch' -Unset
    if ($driverExit -eq 98) { throw 'Batch changed the unset driver environment.' }
    if ($driverExit -ne 1) { throw 'A partial batch did not fail.' }
    if ($output -match 'sensitive child|test-only') { throw 'Child output or secrets escaped.' }
    $result = Get-Content $summary -Raw | ConvertFrom-Json
    if ($result.tenants.Count -ne 3 -or @($result.tenants | Where-Object Status -eq 'Succeeded').Count -ne 1) { throw 'Incorrect per-tenant results.' }
    $warning = $result.tenants | Where-Object Tenant -eq 'Tenant 3'
    if ($warning.Status -ne 'Assignment warning' -or $warning.ExitCode -ne 0) { throw 'Missing assignment warning in tenant result.' }
    if ((Get-Content $summary -Raw) -match 'sensitive child|test-only') { throw 'Private child output leaked into summary.' }
    if ($output -notmatch 'Tenant 3\s+Assignment warning') { throw 'Missing assignment warning in table.' }
    if (($result.tenants | Where-Object Tenant -eq 'Tenant 2').ExitCode -ne 7) { throw 'Child failure code was lost.' }
    $report = & (Get-Process -Id $PID).Path -NoProfile -File $batch -TenantManifest $manifest -UpdateAll -IntuneBrewPath $stub -SummaryPath $summary 2>&1 | Out-String
    $batchExit = $LASTEXITCODE
    $json = Get-Content $summary -Raw
    $rows = ($json | ConvertFrom-Json).tenants
    if ($batchExit -ne 1 -or $rows.Count -ne 3 -or ($rows.Status -join ',') -ne 'Incomplete,Failed,Incomplete' -or
        ($rows.ExitCode -join ',') -ne '0,7,0' -or @($rows | Where-Object SkippedApps).Count -ne 3 -or
        $rows[0].AssignmentWarning -or !$rows[2].AssignmentWarning) {
        throw 'Skipped apps must remain visible alongside assignment warnings and failures.'
    }
    if ($report -notmatch 'Tenant 1\s+Incomplete' -or $report -notmatch 'Tenant 3.*assignment warning' -or
        ($report + $json) -match 'sensitive child|test-only') {
        throw 'The batch hid a warning or exposed private tenant output.'
    }
    @{ tenants = @($tenants[0]) } | ConvertTo-Json -Depth 4 | Set-Content $manifest
    & (Get-Process -Id $PID).Path -NoProfile -File $batch -TenantManifest $manifest -UpdateAll -IntuneBrewPath $stub -SummaryPath $summary *> $null
    if ($LASTEXITCODE -ne 0 -or (Get-Content $summary -Raw | ConvertFrom-Json).tenants[0].Status -ne 'Incomplete') {
        throw 'Skipped apps alone must not fail the batch or count as a complete scan.'
    }
    $config = Get-Content (Join-Path $root 'tenant 2.json') -Raw | ConvertFrom-Json
    $config.testExitCode = 0
    $config | ConvertTo-Json | Set-Content (Join-Path $root 'tenant 2.json')
    # Both processes must start before either can finish.
    foreach ($number in 1, 2) {
        $path = Join-Path $root "tenant $number.json"
        $item = Get-Content $path -Raw | ConvertFrom-Json
        $item | Add-Member -NotePropertyName waitFor -NotePropertyValue (Join-Path $root "tenant $(3 - $number).json.trace")
        $item | ConvertTo-Json | Set-Content $path
    }
    $overlap = Join-Path $root 'overlap.json'
    @{ tenants = @($tenants[0]) } | ConvertTo-Json -Depth 4 | Set-Content $overlap
    @{ tenants = @($tenants[1], $tenants[2]) } | ConvertTo-Json -Depth 4 | Set-Content $manifest
    Invoke-TestDriver 'successful batch' -Overlap $overlap
    if ((Get-Content "$summary.extra" -Raw | ConvertFrom-Json).tenants[0].Status -ne 'Succeeded') { throw 'Overlapping batch failed.' }
    if ($driverExit -ne 0) { throw 'Successful batch failed.' }
    # Simulate a process that exits cleanly before the runner can confirm completion.
    $config | Add-Member -NotePropertyName stopEarly -NotePropertyValue $true
    $config | ConvertTo-Json | Set-Content (Join-Path $root 'tenant 2.json')
    @{ tenants = @($tenants[1]) } | ConvertTo-Json -Depth 4 | Set-Content $manifest
    Invoke-TestDriver 'incomplete batch'
    $incomplete = (Get-Content $summary -Raw | ConvertFrom-Json).tenants
    if ($driverExit -ne 1 -or $incomplete.Count -ne 1 -or $incomplete[0].Status -ne 'Failed' -or
        $incomplete[0].ExitCode -ne 1 -or (Get-Content (Join-Path $root 'tenant 2.json.trace') -Raw) -notmatch 'early process exit 0') {
        throw 'A zero exit without completion must fail the batch.'
    }
    'Start-Sleep -Seconds 90' | Set-Content -LiteralPath $stub
    $log = & (Get-Process -Id $PID).Path -NoProfile -File $batch -TenantManifest $manifest -UpdateAll -IntuneBrewPath $stub -SummaryPath $summary -TenantTimeoutSeconds 1 2>&1 | Out-String
    if ($LASTEXITCODE -ne 1 -or $log -notmatch 'timed out' -or
        (Get-Content $summary -Raw | ConvertFrom-Json).tenants[0].ExitCode -ne 124) { throw "Silent child timeout failed: $log" }
    $tenants[1].configFile = $tenants[0].configFile
    @{ tenants = $tenants } | ConvertTo-Json -Depth 4 | Set-Content $manifest
    Invoke-TestDriver 'duplicate tenants' -PlanOnly
    if ($driverExit -eq 0) { throw 'Duplicate tenants accepted.' }
    Write-Host 'Batch isolation, partial failure, dry run, and validation tests passed.'
}
catch {
    Write-Host "Driver ($phase), exit ${driverExit}:`n$output"
    if ($summary -and [IO.File]::Exists($summary)) {
        Write-Host "Tenant results:`n$([IO.File]::ReadAllText($summary))"
    } else { Write-Host 'No tenant summary written.' }
    if ([IO.File]::Exists("$summary.extra")) {
        Write-Host "Overlapping batch results:`n$([IO.File]::ReadAllText("$summary.extra"))"
    }
    foreach ($number in 1..3) {
        $trace = Join-Path $root "tenant $number.json.trace"
        Write-Host "Tenant $number trace:"
        if ([IO.File]::Exists($trace)) { Write-Host ([IO.File]::ReadAllText($trace)) }
        else { Write-Host 'No trace written.' }
    }
    throw
}
finally {
    $env:DOTNET_MultiCoreJitMinNumCpus = $previousJitMinimum
    Remove-Item $root -Recurse -Force
}
