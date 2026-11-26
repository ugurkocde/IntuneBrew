$ErrorActionPreference = 'Stop'

function Invoke-GeneratedScript {
    param([Parameter(Mandatory)][string]$Command)
    $path = Join-Path ([IO.Path]::GetTempPath()) "IntuneBrew-DryRunTest-$([guid]::NewGuid().ToString('N')).ps1"
    $created = $false
    try {
        $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $created = $true
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
        try { $writer.Write($Command) } finally { $writer.Dispose() }
        $output = (& pwsh -NoProfile -NonInteractive -OutputFormat Text -File $path 2>&1 | Out-String)
        [pscustomobject]@{ Output = $output; ExitCode = $LASTEXITCODE }
    }
    finally {
        if ($created) { Remove-Item -LiteralPath $path -Force }
    }
}

$sourcePath = Join-Path $PSScriptRoot '../IntuneBrew.ps1'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($sourcePath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
if ('DryRun' -notin $ast.ParamBlock.Parameters.Name.VariablePath.UserPath) { throw 'DryRun parameter is missing.' }
$requiredFunctions = @('Compare-VersionSegments', 'ConvertTo-UnraidRevisionVersion', 'ConvertTo-NumericBundleVersion', 'Compare-NumericBundleVersion', 'Convert-VersionToSortable', 'Select-LatestAppRecord', 'Test-NewerVersion')
$functions = foreach ($name in $requiredFunctions) {
    $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
    if (-not $definition) { throw "Required function not found: $name" }
    foreach ($command in $definition.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $dependency = $command.GetCommandName()
        if ($dependency -in @('ConvertTo-UnraidRevisionVersion', 'ConvertTo-NumericBundleVersion', 'Compare-NumericBundleVersion', 'Select-LatestAppRecord') -and $dependency -notin $requiredFunctions) { throw "Unextracted dependency: $dependency" }
    }
    $definition.Extent.Text
}
$guard = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($DryRun -and') } | Select-Object -First 1
if (-not $guard) { throw 'DryRun selection validation is missing.' }
foreach ($options in @(@{ UpdateAll = $false }, @{ UpdateAll = $true; Upload = 'example' }, @{ UpdateAll = $true; LocalFile = $true })) {
    $rejected = $false
    try {
        & {
            $DryRun = $true; $UpdateAll = $options.UpdateAll; $Upload = $options.Upload; $LocalFile = $options.LocalFile
            Invoke-Expression $guard.Extent.Text
        }
    }
    catch { $rejected = $true }
    if (-not $rejected) { throw 'Unsafe DryRun selection was accepted.' }
}
$source = $ast.Extent.Text
$tail = $source.Substring($source.IndexOf('Write-Host "Fetching current Intune app versions..."'))
$fixture = @(
    @{ FormattedName = 'Update Me'; AppKey = 'update_me'; IntuneVersion = '1.0'; GitHubVersion = '2.0'; SecurityHeld = $false },
    @{ FormattedName = 'Current'; AppKey = 'current'; IntuneVersion = '2.0'; GitHubVersion = '2.0'; SecurityHeld = $false },
    @{ FormattedName = 'Absent'; AppKey = 'absent'; IntuneVersion = 'Not in Intune'; GitHubVersion = '2.0'; SecurityHeld = $false },
    @{ FormattedName = 'VPP'; AppKey = 'vpp'; IntuneVersion = 'Managed via VPP'; GitHubVersion = '2.0'; SecurityHeld = $false },
    @{ FormattedName = 'Held'; AppKey = 'held'; IntuneVersion = '1.0'; GitHubVersion = '2.0'; SecurityHeld = $true }
)
$heldLines = @('HELD: Held [held] (1.0 -> 2.0)', '  Held [held]: 1.0 -> 2.0 (held by security policy)')
foreach ($case in @(
    @{ Apps = $fixture; ExitCode = 2; Summary = '1 available update(s), 1 held'; Expected = @('  Update Me [update_me]: 1.0 -> 2.0') + $heldLines },
    @{ Apps = @($fixture[0]); ExitCode = 0; Summary = '1 available update(s), 0 held'; Expected = @('  Update Me [update_me]: 1.0 -> 2.0') },
    @{ Apps = @($fixture[1]); ExitCode = 0; Summary = '0 available update(s), 0 held'; Expected = @() },
    @{ Apps = @($fixture[4]); ExitCode = 2; Summary = '0 available update(s), 1 held'; Expected = $heldLines }
)) {
    $json = ConvertTo-Json -InputObject @($case.Apps) -Compress
    $command = @"
`$ErrorActionPreference = 'Stop'
`$UpdateAll = `$true; `$DryRun = `$true; `$PreserveAssignments = [switch]`$true
function Get-IntuneApp { ConvertFrom-Json '$json' }
function Disconnect-MgGraph { Write-Host 'DISCONNECTED' }
function Invoke-MgGraphRequest { throw 'Unexpected Graph request' }
function Invoke-WebRequest { throw 'Unexpected download' }
function Get-IntuneAppAssignment { throw 'Unexpected assignment processing' }
$($functions -join "`n")
$tail
throw 'DryRun did not exit before deployment'
"@
    $result = Invoke-GeneratedScript -Command $command
    $output = $result.Output
    if ($result.ExitCode -ne $case.ExitCode) { throw "Unexpected dry-run exit code: $($result.ExitCode)`n$output" }
    foreach ($expected in @($case.Summary) + @($case.Expected) + @('No installers downloaded', 'DISCONNECTED')) {
        if ($expected -and -not $output.Contains($expected)) { throw "Missing '$expected':`n$output" }
    }
    foreach ($excluded in @('  Current', '  Absent', '  VPP', 'Unexpected', 'did not exit')) {
        if ($output.Contains($excluded)) { throw "Unexpected '$excluded':`n$output" }
    }
}
$lookup = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-IntuneApp' }, $true)
if (-not $lookup) { throw 'Required function not found: Get-IntuneApp' }
$failurePolicy = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('$ErrorActionPreference = "Stop"')
} | Select-Object -First 1
if (-not $failurePolicy) { throw 'Error handling policy not found.' }
foreach ($scenario in @('invalid-url', 'metadata', 'graph', 'vpp', 'graph-nonterminating')) {
    $command = @"
`$ErrorActionPreference = 'Continue'
`$UpdateAll = `$true; `$DryRun = `$true; `$NonInteractive = `$false
$($failurePolicy.Extent.Text)
`$githubJsonUrls = @('https://example.test/fixture.json')
function Test-ValidUrl { '$scenario' -ne 'invalid-url' }
function Get-GitHubAppInfo {
    if ('$scenario' -eq 'metadata') { return `$null }
    return @{ name = 'Fixture'; version = '2.0' }
}
function Get-FormattedAppName { param(`$BaseName) `$BaseName }
function Get-IntuneAppCollection {
    param(`$Filter)
    if ('$scenario' -eq 'vpp' -and `$Filter -notmatch 'macOsVppApp') { return @{ value = @() } }
    if ('$scenario' -eq 'graph-nonterminating') {
        Write-Error 'Simulated Graph lookup failure'
        return @{ value = @() }
    }
    throw 'Simulated Graph lookup failure'
}
function Disconnect-MgGraph { }
$($lookup.Extent.Text)
$tail
"@
    $result = Invoke-GeneratedScript -Command $command
    $output = $result.Output
    if ($result.ExitCode -eq 0) { throw "DryRun reported success after $scenario lookup failure:`n$output" }
    if ($output.Contains('0 available update(s)')) { throw "DryRun reported a clean scan after $scenario failure." }
    $expected = if ($scenario -in @('invalid-url', 'metadata')) { 'https://example.test/fixture.json' } else { 'Simulated Graph lookup failure' }
    if (-not $output.Contains($expected)) { throw "Lookup error context missing for ${scenario}:`n$output" }
}
# Catalog keys come from the resolved manifest URL (not the display name) and reach every report line.
$command = @"
`$ErrorActionPreference = 'Stop'
`$UpdateAll = `$true; `$DryRun = `$true; `$NonInteractive = `$false
`$githubJsonUrls = @('https://example.test/Apps/fixture_key.json', 'https://example.test/Apps/held_key.json')
function Test-ValidUrl { `$true }
function Get-GitHubAppInfo { param(`$Url) if (`$Url.EndsWith('/held_key.json')) { @{ name = 'Held Display'; version = '2.0' } } else { @{ name = 'Display Name'; version = '2.0' } } }
function Get-FormattedAppName { param(`$BaseName) `$BaseName }
function Get-IntuneAppCollection { param(`$Filter) @{ value = @(@{ id = 'fixture'; primaryBundleVersion = '1.0' }) } }
function Get-AppCveInfo { param(`$appKey) `$script:cveKey = `$appKey; Write-Host "CVE_KEY=`$appKey"; @{ vulnerabilities = @() } }
function Get-CveUpdateImpact { [pscustomobject]@{ Held = (`$script:cveKey -eq 'held_key') } }
function Write-CveUpdateImpact { }
function Disconnect-MgGraph { Write-Host 'DISCONNECTED' }
function Invoke-MgGraphRequest { throw 'Unexpected Graph request' }
function Invoke-WebRequest { throw 'Unexpected download' }
function Get-IntuneAppAssignment { throw 'Unexpected assignment processing' }
$($functions -join "`n")
$($lookup.Extent.Text)
$tail
throw 'DryRun did not exit before deployment'
"@
$result = Invoke-GeneratedScript -Command $command
$output = $result.Output
if ($result.ExitCode -ne 2) { throw "Unexpected catalog key dry-run exit code: $($result.ExitCode)`n$output" }
foreach ($expected in @(
    'Display Name [fixture_key]: Update available', 'Held Display [held_key]: Update available',
    'CVE_KEY=fixture_key', 'CVE_KEY=held_key',
    'HELD: Held Display [held_key] (1.0 -> 2.0)',
    '1 available update(s), 1 held',
    '  Display Name [fixture_key]: 1.0 -> 2.0',
    '  Held Display [held_key]: 1.0 -> 2.0 (held by security policy)',
    'No installers downloaded', 'DISCONNECTED'
)) {
    if (-not $output.Contains($expected)) { throw "Missing catalog key output '$expected':`n$output" }
}
foreach ($excluded in @('display_name', 'held_display', 'Unexpected', 'did not exit')) {
    if ($output.Contains($excluded)) { throw "Unexpected '$excluded':`n$output" }
}
$authStart = $source.IndexOf('$authenticated = $false')
$authEnd = $source.IndexOf('# Authentication END', $authStart)
if ($authStart -lt 0 -or $authEnd -lt 0) { throw 'Authentication test boundary not found.' }
$authSetup = $source.Substring($authStart, $authEnd - $authStart)
$catalogSetup = $ast.EndBlock.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.Extent.Text.Contains('$supportedApps = Invoke-RestMethod')
} | Select-Object -First 1
if (-not $catalogSetup) { throw 'Catalog setup test boundary not found.' }
foreach ($scenario in @('invalid-config', 'config-read', 'auth-method', 'auth-failure', 'invalid-choice', 'file-picker', 'app-permissions', 'interactive-permissions', 'catalog-fetch', 'empty-catalog')) {
    foreach ($dryRunMode in @($true, $false)) {
        $setup = if ($scenario -in @('catalog-fetch', 'empty-catalog')) { $catalogSetup.Extent.Text } else { $authSetup }
        $modeLiteral = if ($dryRunMode) { '$true' } else { '$false' }
        $command = @"
`$ErrorActionPreference = 'Continue'
`$DryRun = $modeLiteral; `$NonInteractive = `$false; `$UpdateAll = `$true
`$ConfigFile = if ('$scenario' -in @('invalid-choice', 'file-picker', 'interactive-permissions')) { `$null } else { 'mock-config.json' }
`$requiredPermissions = @('DeviceManagementApps.ReadWrite.All')
`$githubJsonUrls = @(); `$localJsonOverrides = @{}
function Test-AuthConfig { '$scenario' -ne 'invalid-config' }
function Get-Content {
    if ('$scenario' -eq 'config-read') { throw 'Simulated configuration read failure' }
    if ('$scenario' -eq 'auth-method') { return '{"authMethod":"Unsupported"}' }
    return '{"authMethod":"Certificate","tenantId":"11111111-1111-1111-1111-111111111111"}'
}
function Connect-WithCertificate { '$scenario' -ne 'auth-failure' }
function Connect-Interactive { `$true }
function Show-FilePickerDialog { `$null }
function Read-Host {
    param(`$Prompt)
    if ('$scenario' -eq 'file-picker') { return '1' }
    if ('$scenario' -eq 'interactive-permissions' -and `$Prompt -like '*choice*') { return '3' }
    return 'n'
}
function Get-MgContext { [pscustomobject]@{ TenantId = '11111111-1111-1111-1111-111111111111'; Scopes = @() } }
function Invoke-RestMethod {
    if ('$scenario' -eq 'catalog-fetch') { throw 'Simulated catalog fetch failure' }
    return [pscustomobject]@{}
}
$setup
Write-Host 'SETUP_COMPLETED'
"@
        $result = Invoke-GeneratedScript -Command $command
        $output = $result.Output
        $expectedCode = if ($dryRunMode) { 1 } else { 0 }
        if ($result.ExitCode -ne $expectedCode -or $output.Contains('SETUP_COMPLETED')) {
            throw "Incorrect setup failure exit for $scenario (DryRun=$dryRunMode): $($result.ExitCode), expected $expectedCode`n$output"
        }
    }
}
Write-Host 'Dry-run selection, filtering, holds, catalog keys, deployment isolation, lookup failures, and setup failure exits passed.'
