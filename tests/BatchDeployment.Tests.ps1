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
    if (-not $NonInteractive -or $Upload.Count -ne 2) { Trace-Step 'invalid arguments, exit 4'; exit 4 }
    if ((Split-Path (Get-Location) -Leaf) -notlike 'IntuneBrewBatch-*') { Trace-Step 'invalid directory, exit 5'; exit 5 }
    $config = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    Trace-Step 'config read'
    if ($config.stopEarly) {
        Trace-Step 'early process exit 0'
        [Environment]::Exit(0)
    }
    # An exclusive marker proves tenants do not share a working directory.
    [IO.File]::Open('exclusive.lock', [IO.FileMode]::CreateNew).Dispose()
    Trace-Step 'lock created'
    Start-Sleep -Milliseconds 100
    Write-Output 'sensitive child output must not be aggregated'
    if ($ConfigFile -like '*tenant 3.json') {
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
param($Batch, $Manifest, $Stub, $Summary, [switch]$PlanOnly, [switch]$Unset)
$expected = if ($Unset) { $null } else { '17' }
$env:DOTNET_MultiCoreJitMinNumCpus = $expected
& $Batch -TenantManifest $Manifest -IntuneBrewPath $Stub -Upload @('one', 'two') -SummaryPath $Summary -ThrottleLimit 2 -WhatIf:$PlanOnly
if ($env:DOTNET_MultiCoreJitMinNumCpus -cne $expected) {
    Write-Output 'Batch did not restore the driver environment.'
    exit 98
}
exit $LASTEXITCODE
'@ | Set-Content $driver
    function Invoke-TestDriver($phase, [switch]$PlanOnly, [switch]$Unset) {
        # Keep a previous deployment's results out of the current failure report.
        $script:phase = $phase
        $script:summary = Join-Path $root "$phase.json"
        Get-ChildItem -LiteralPath $root -Filter '*.trace' | Remove-Item
        $script:output = & pwsh -NoProfile -File $driver $batch $manifest $stub $summary -PlanOnly:$PlanOnly -Unset:$Unset 2>&1 | Out-String
        $script:driverExit = $LASTEXITCODE
    }
    Invoke-TestDriver 'dry run' -PlanOnly
    if ($driverExit -ne 0 -or (Test-Path $summary)) { throw 'WhatIf performed a deployment.' }
    Invoke-TestDriver 'partial batch' -Unset
    if ($driverExit -ne 1) { throw 'A partial batch did not fail.' }
    if ($output -match 'sensitive child|test-only') { throw 'Child output or secrets escaped.' }
    $result = Get-Content $summary -Raw | ConvertFrom-Json
    if ($result.tenants.Count -ne 3 -or @($result.tenants | Where-Object Status -eq 'Succeeded').Count -ne 1) { throw 'Incorrect per-tenant results.' }
    $warning = $result.tenants | Where-Object Tenant -eq 'Tenant 3'
    if ($warning.Status -ne 'Assignment warning' -or $warning.ExitCode -ne 0) { throw 'Missing assignment warning in tenant result.' }
    if ((Get-Content $summary -Raw) -match 'sensitive child|test-only') { throw 'Private child output leaked into summary.' }
    if ($output -notmatch 'Tenant 3\s+Assignment warning') { throw 'Missing assignment warning in table.' }
    if (($result.tenants | Where-Object Tenant -eq 'Tenant 2').ExitCode -ne 7) { throw 'Child failure code was lost.' }
    $config = Get-Content (Join-Path $root 'tenant 2.json') -Raw | ConvertFrom-Json
    $config.testExitCode = 0
    $config | ConvertTo-Json | Set-Content (Join-Path $root 'tenant 2.json')
    Invoke-TestDriver 'successful batch'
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
