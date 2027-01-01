$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($name in @('Test-LocalUploadArguments', 'New-LocalUploadInfo', 'Get-GitHubAppInfo', 'Test-ValidUrl')) {
    $function = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    Invoke-Expression $function.Extent.Text
}
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    $path = Join-Path $root 'Company VPN.pkg'
    Set-Content -LiteralPath $path -Value 'fixture'
    $config = Join-Path $root 'config.json'
    @{ name = 'Company VPN'; version = '1.2.3'; bundleId = 'com.example.vpn' } | ConvertTo-Json | Set-Content $config
    $info = New-LocalUploadInfo -Path $path -MetadataPath $config -Version '1.2.4'
    if ($info.version -ne '1.2.4' -or $info.name -ne 'Company VPN' -or $info.sha -ne (Get-FileHash $path).Hash) { throw 'Metadata or checksum incorrect.' }
    if ($info.url -notmatch '^file:' -or $info.localManifestDirectory -ne $root) { throw 'Installer source incorrect.' }
    $script:ExplicitLocalAppInfo = $info
    if (-not (Test-ValidUrl 'local-upload://selected')) { throw 'Explicit upload was rejected.' }
    if ((Get-GitHubAppInfo 'local-upload://selected').bundleId -ne 'com.example.vpn') { throw 'Local upload did not enter the normal metadata flow.' }
    $threw = $false
    try { New-LocalUploadInfo -Path $path -Name 'Incomplete' | Out-Null } catch { $threw = $true }
    if (-not $threw) { throw 'Incomplete metadata accepted.' }
    @{ name = 'Company VPN'; version = '1'; bundleId = 'com.example.vpn'; sha = ('0' * 64) } | ConvertTo-Json | Set-Content $config
    $threw = $false
    try { New-LocalUploadInfo -Path $path -MetadataPath $config | Out-Null } catch { $threw = $true }
    if (-not $threw) { throw 'Incorrect checksum accepted.' }
    Write-Host 'Explicit local upload metadata tests passed.'
}
finally { Remove-Item $root -Recurse -Force }

Test-LocalUploadArguments -Options @{}
foreach ($key in @('LocalFilePath', 'LocalFileConfig', 'LocalFileAppName', 'LocalFileVersion', 'LocalFileBundleID')) {
    $threw = $false
    try { Test-LocalUploadArguments -Options @{ $key = '  ' } } catch { $threw = $true }
    if (-not $threw) { throw "Explicit blank $key was accepted." }
}

function Test-BoundLocalArguments {
    param([string]$LocalFilePath)
    Test-LocalUploadArguments -Options $PSBoundParameters
}
Test-BoundLocalArguments -LocalFilePath 'valid.pkg'
$threw = $false
try { Test-BoundLocalArguments -LocalFilePath '' } catch { $threw = $true }
if (-not $threw) { throw 'Blank input in real PSBoundParameters was accepted.' }

# Run the local branch in a separate process to check its actual exit code.
$local = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($LocalFile) {') }
$helpers = $ast.EndBlock.Statements | Where-Object { $_.Name -in 'Test-UploadFailure','Wait-IntuneUpload' }
$fixture = @'
param([switch]$LocalFile, $FailAt)
$installScripts = @{}
function Show-FilePickerDialog { Join-Path $PSScriptRoot 'fixture.pkg' }
function Read-Host { 'Fixture' }
function Get-FormattedAppName { 'Fixture' }
function Set-IntuneVersionDetection {}
function EncryptFile { Set-Content $encryptedFilePath 'test' }
function Remove-LocalAppFile { Remove-Item $encryptedFilePath; Remove-Item $stage }
function Start-Sleep {}
function UploadFileToAzureStorage {}
function Disconnect-MgGraph {}
function Invoke-MgGraphRequest {
    param($Method, $Uri)
    if ($Method -eq 'POST') {
        if ($Uri -like '*/commit') { $script:committed = $true; return }
        return @{ id='11111111-1111-1111-1111-111111111111' }
    }
    if ($Method -ne 'GET') { return }
    if ($Uri -notlike '*/files/*') { return @{publishingState='published'; committedContentVersion=$contentVersion.id} }
    $wait = if ($script:committed) { 'Commit' } else { 'Storage' }
    if ($wait -eq $FailAt) {
        Write-Host "Reading $wait"
        if (!$script:failed) { $script:failed = $true; throw [IO.IOException]::new('HTTP 500 local read failed') }
    }
    if ($script:committed) { return @{uploadState='commitFileSuccess'} }
    return @{uploadState='azureStorageUriRequestSuccess'; azureStorageUri='fixture'}
}
'@
$dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
try {
    Set-Content "$dir/fixture.pkg" 'test'
    Set-Content "$dir/local.ps1" @($fixture; $helpers.Extent.Text; $local.Extent.Text)
    foreach ($wait in 'Storage','Commit') {
        $log = & (Get-Process -Id $PID).Path -NoProfile -File "$dir/local.ps1" -LocalFile -FailAt $wait 2>&1 | Out-String
        if ($LASTEXITCODE -ne 1 -or [regex]::Matches($log, "Reading $wait").Count -ne 1 -or
            $log -notmatch 'HTTP 500 local read failed' -or $log -match 'Successfully uploaded|Operation completed successfully') {
            throw "Unexpected local $wait result ($LASTEXITCODE) $log"
        }
    }
}
finally { Remove-Item $dir -Recurse -Force }
