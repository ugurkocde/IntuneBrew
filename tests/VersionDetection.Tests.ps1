$ErrorActionPreference = 'Stop'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$allowlist = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and
    $node.GetCommandName() -eq 'Set-Variable' -and
    $node.Extent.Text -match '-Name RollingBootstrapRecipes\b'
}, $true)
Invoke-Expression $allowlist.Extent.Text
if ($script:RollingBootstrapRecipes.Count -ne 1 -or $script:RollingBootstrapRecipes[0] -cne 'logi-options-silent-v1') {
    throw 'The rolling-bootstrap allowlist must contain only the Logitech Options+ recipe.'
}

foreach ($name in @('Set-IntuneVersionDetection', 'Get-GitHubAppInfo')) {
    $function = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name
    }, $true)
    Invoke-Expression $function.Extent.Text
}

function Invoke-RestMethod {
    param($Uri, $Method)
    if ($Uri -ne 'https://example.invalid/logitech_options.json' -or $Method -ne 'Get') {
        throw 'Unexpected manifest request.'
    }
    Get-Content -LiteralPath (Join-Path $PSScriptRoot '../Apps/logitech_options.json') -Raw | ConvertFrom-Json
}
$rollingManifest = Get-GitHubAppInfo 'https://example.invalid/logitech_options.json'
foreach ($payload in @(@{}, @{ ignoreVersionDetection = $false })) {
    $payload.primaryBundleVersion = $rollingManifest.version
    $payload.includedApps = @(@{ bundleId = $rollingManifest.bundleId; bundleVersion = $rollingManifest.version })
    Set-IntuneVersionDetection -Payload $payload -Options @{} -Manifest $rollingManifest
    if ($payload.ignoreVersionDetection -ne $true) { throw 'The rolling recipe did not enable bundle ID detection.' }
    if ($payload.primaryBundleVersion -ne $rollingManifest.version -or
        $payload.includedApps[0].bundleVersion -ne $rollingManifest.version -or
        $payload.includedApps[0].bundleId -ne $rollingManifest.bundleId) {
        throw 'Device detection changed the bundle metadata.'
    }
}

$warnings = & {
    param([switch]$IgnoreVersionDetection)
    $payload = @{}
    Set-IntuneVersionDetection -Payload $payload -Options $PSBoundParameters -Manifest $rollingManifest
    if ($payload.ignoreVersionDetection -ne $false) { throw 'Explicit false switch binding was lost.' }
} -IgnoreVersionDetection:$false 3>&1
if (@($warnings).Count -ne 1 -or $warnings -isnot [System.Management.Automation.WarningRecord] -or
    $warnings.Message -notmatch 'will mismatch on macOS 15\+ for this self-updating app') {
    throw 'Explicit version detection for a rolling recipe did not warn about the macOS 15+ mismatch.'
}

$payload = @{}
Set-IntuneVersionDetection -Payload $payload -Options @{ IgnoreVersionDetection = $true } -Manifest @{}
if ($payload.ignoreVersionDetection -ne $true) { throw 'Explicit true was ignored for a manifest without a recipe.' }

$otherManifests = @(
    $null
    @{}
    @{ packaging_recipe = 'git-gui-tcltk-v1' }
    @{ packaging_recipe = 'font-pkg-v1' }
    @{ packaging_recipe = 'azure-cli-universal-v1' }
    @{ packaging_recipe = 'unknown-recipe' }
    @{ packaging_recipe = @('logi-options-silent-v1') }
)
foreach ($manifest in $otherManifests) {
    $payload = @{}
    Set-IntuneVersionDetection -Payload $payload -Options @{} -Manifest $manifest
    if ($payload.ContainsKey('ignoreVersionDetection')) { throw 'The omitted option added a detection setting for a manifest without a rolling recipe.' }
    foreach ($value in @($true, $false)) {
        $payload = @{ ignoreVersionDetection = $value }
        Set-IntuneVersionDetection -Payload $payload -Options @{} -Manifest $manifest
        if ($payload.ignoreVersionDetection -ne $value) { throw 'The omitted option changed an existing detection setting for a manifest without a rolling recipe.' }
    }
}

$payload = @{}
Set-IntuneVersionDetection -Payload $payload -Options @{ IgnoreAppVersion = $true } -Manifest @{}
if ($payload.ContainsKey('ignoreVersionDetection')) { throw 'The catalog comparison flag changed device detection.' }
$payload = @{}
Set-IntuneVersionDetection -Payload $payload -Options @{ IgnoreAppVersion = $true } -Manifest $rollingManifest
if ($payload.ignoreVersionDetection -ne $true) { throw 'The catalog comparison flag suppressed bundle ID detection.' }

$calls = $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Set-IntuneVersionDetection'
}, $true)
if ($calls.Count -eq 0) { throw 'No upload call sites were found for Set-IntuneVersionDetection.' }
foreach ($call in $calls) {
    $manifestParameter = $call.CommandElements | Where-Object {
        $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Manifest'
    }
    if (-not $manifestParameter) { throw "Set-IntuneVersionDetection is missing -Manifest at line $($call.Extent.StartLineNumber)." }
}
Write-Host 'Version detection parameter tests passed.'
