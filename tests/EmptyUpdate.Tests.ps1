$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) "EmptyUpdate-$([guid]::NewGuid())"
$module = Join-Path $root 'Microsoft.Graph.Authentication'
[IO.Directory]::CreateDirectory($module) | Out-Null
try {
    $local = New-Item -ItemType Directory -Path "$root/local"
    '{"name":"Local","version":"1.0"}' | Set-Content "$local/local.json"
    $cli = (Resolve-Path "$PSScriptRoot/../IntuneBrew.ps1").Path
    $batch = (Resolve-Path "$PSScriptRoot/../Invoke-IntuneBrewBatch.ps1").Path
    @{ tenantId = [guid]::NewGuid(); appId = [guid]::NewGuid(); certificateThumbprint = 'fixture' } |
        ConvertTo-Json | Set-Content "$root/config.json"
    @{ tenants = @(@{ name = 'Empty'; configFile = 'config.json' }) } |
        ConvertTo-Json -Depth 3 | Set-Content "$root/tenants.json"

    @'
function Connect-MgGraph {
    param($TenantId)
    if ($env:Scenario -eq 'auth') { throw 'Sign-in failed' }
    $script:tenant = $TenantId
}
function Get-MgContext { @{ TenantId = $script:tenant; Scopes = 'DeviceManagementApps.ReadWrite.All','Group.Read.All' } }
function Disconnect-MgGraph { Write-Host 'DISCONNECTED' }
function Invoke-MgGraphRequest {
    param($Uri)
    $raw = switch -Wildcard ($env:Scenario) {
        'lookup' { throw 'Lookup failed' }
        'missing-value' { '{}' }
        'null-value' { '{"value":null}' }
        'null-response' { 'null' }
        'unmatched*' { '{"value":[{"displayName":"Other"},{"displayName":"Another"}]}' }
        'matched' { '{"value":[{"displayName":"Fixture","primaryBundleVersion":"1.0","id":"app"}]}' }
        'page-two' {
            if ($Uri -like '*/page2') { throw 'Second page failed' }
            if ($Uri -like '*$select=*') {
                '{"value":[{"displayName":"Other"}],"@odata.nextLink":"https://graph.microsoft.com/beta/page2"}'
            } else { '{"value":[{"displayName":"Fixture","primaryBundleVersion":"1.0","id":"app"}]}' }
        }
        default { '{"value":[]}' }
    }
    ConvertFrom-Json -InputObject $raw -AsHashtable -NoEnumerate
}
'@ | Set-Content "$module/Microsoft.Graph.Authentication.psm1"

    # The batch runner passes the same switches to this driver as to the CLI.
    @'
param($ConfigFile, [switch]$UpdateAll, [switch]$NonInteractive, [switch]$DryRun,
      [switch]$UseExistingIntuneApp, [switch]$PreserveAssignments, $Upload, $BulkUpload, $LocalJsonDirectory)
$env:PSModulePath = $PSScriptRoot + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
$ErrorActionPreference = 'Stop'
$stub = Join-Path $PSScriptRoot 'Microsoft.Graph.Authentication/Microsoft.Graph.Authentication.psm1'
if (Get-Module -ListAvailable Microsoft.Graph* | Where-Object Path -ne $stub) { throw 'Unexpected Graph module' }
Import-Module $stub
function Read-Host { 'unknown' }
function Invoke-WebRequest { throw 'Unexpected download' }
function Invoke-RestMethod {
    param($Uri)
    if ($Uri -like '*/fixture.json') { return @{ name = 'Fixture'; version = '1.0' } }
    $raw = switch ($env:Scenario) {
        'catalog' { throw 'Catalog failed' }
        'empty-catalog' { '{}' }
        'empty-local' { '{}' }
        'truncated' { '{"fixture":"https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/fi' }
        'html' { '<html><body>Proxy error</body></html>' }
        'error-object' { '{"message":"Not Found"}' }
        default { '{"fixture":"https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/fixture.json"}' }
    }
    # Invoke-RestMethod returns the original text when JSON parsing fails.
    try { ConvertFrom-Json -InputObject $raw -NoEnumerate -ErrorAction Stop }
    catch { $raw }
}
& $env:TestCli @PSBoundParameters
exit $LASTEXITCODE
'@ | Set-Content "$root/driver.ps1"

    $cases = @(
        foreach ($kind in 'empty','unmatched') {
            @{ Name = $kind; Options = '-UpdateAll' }
            @{ Name = "$kind-auto"; Options = '-UpdateAll','-NonInteractive' }
            @{ Name = "$kind-dry"; Options = '-UpdateAll','-DryRun' }
        }
        @{ Name = 'batch' }
        @{ Name = 'auth'; Options = '-UpdateAll','-DryRun'; Error = 'Sign-in failed' }
        @{ Name = 'catalog'; Options = '-UpdateAll','-NonInteractive'; Error = 'Catalog failed' }
        foreach ($mode in '-NonInteractive','-DryRun') {
            foreach ($kind in 'empty-catalog','empty-local','truncated','html','error-object') {
                $options = @('-UpdateAll', $mode)
                if ($kind -eq 'empty-local') { $options += '-LocalJsonDirectory', $local.FullName }
                @{ Name = $kind; Options = $options; Error = 'catalogue is empty or invalid' }
            }
            foreach ($kind in 'missing-value','null-value','null-response') {
                @{ Name = $kind; Options = '-UpdateAll',$mode; Error = 'Falling back to full catalogue scan' }
            }
        }
        @{ Name = 'matched'; Options = '-UpdateAll','-DryRun' }
        @{ Name = 'page-two'; Options = '-UpdateAll','-DryRun' }
        @{ Name = 'lookup'; Options = '-UpdateAll','-DryRun'; Error = 'Falling back to full catalogue scan' }
        @{ Name = 'upload'; Options = '-NonInteractive','-Upload','unknown'; Error = 'Unsupported app' }
        @{ Name = 'bulk'; Options = '-NonInteractive','-BulkUpload','99'; Error = '' }
        @{ Name = 'prompt'; Options = '-NonInteractive'; Error = '' }
    )
    $results = $cases | ForEach-Object -Parallel {
        $ErrorActionPreference = 'Stop'
        $root = $using:root
        $case = $_
        $start = [Diagnostics.ProcessStartInfo]::new([Environment]::ProcessPath)
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $start.Environment['PSModulePath'] = $root + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
        $start.Environment['XDG_DATA_HOME'] = $root
        $start.Environment['TestCli'] = $using:cli
        $start.Environment['Scenario'] = $case.Name
        $arguments = if ($case.Name -eq 'batch') {
            $using:batch, '-TenantManifest', "$root/tenants.json", '-IntuneBrewPath', "$root/driver.ps1", '-SummaryPath', "$root/result.json", '-UpdateAll'
        } else {
            "$root/driver.ps1", '-ConfigFile', "$root/config.json"
            $case.Options
        }
        foreach ($arg in @('-NoProfile','-NonInteractive','-File') + $arguments) { $start.ArgumentList.Add($arg) }
        $process = [Diagnostics.Process]::Start($start)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (!$process.WaitForExit(60000)) { $process.Kill($true); throw "Timeout: $($case.Name)" }
        $output = $stdout.Result + $stderr.Result
        $ok = if ($case.ContainsKey('Error')) {
            $process.ExitCode -eq 1 -and (!$case.Error -or $output -match $case.Error) -and $output -notmatch 'Nothing to update'
        } elseif ($case.Name -in 'matched','page-two') {
            $process.ExitCode -eq 0 -and $output.Contains('Up to date (Version: 1.0)') -and
                ($output.Contains('Falling back to full catalogue scan') -eq ($case.Name -eq 'page-two'))
        } elseif ($case.Name -eq 'batch') {
            $result = Get-Content "$root/result.json" -Raw | ConvertFrom-Json
            $process.ExitCode -eq 0 -and $result.tenants.Count -eq 1 -and $result.tenants[0].Status -eq 'Succeeded' -and $result.tenants[0].ExitCode -eq 0
        } else {
            $process.ExitCode -eq 0 -and $output -match 'DISCONNECTED' -and $output -notmatch 'No valid applications' -and
                ($case.Name -notlike 'unmatched*' -or ($output.Contains('Found 2 macOS app(s) in Intune; none match the catalogue by name.') -and
                    $output.Contains('give -AppNamePrefix or -AppNameSuffix.'))) -and
                [regex]::Matches($output, 'Nothing to update').Count -eq 1
        }
        if ($ok) { 'Passed' } else { "$($case.Name) $($case.Options) exited $($process.ExitCode): $output" }
        $process.Dispose()
    } -ThrottleLimit 5
    if ($results.Count -ne $cases.Count) { throw 'Some cases did not complete.' }
    $failures = $results | Where-Object { $_ -ne 'Passed' }
    if ($failures) { throw ($failures -join "`n") }
    Write-Host 'Empty update, batch, lookup failure and explicit selection tests passed.'
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
