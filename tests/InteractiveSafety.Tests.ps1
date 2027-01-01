$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('picker-' + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
try {
    # Substitute only external boundaries in a temporary copy. Keep the actual top-level
    # workflow, file encryption, logo encoding, script options, polling and finally blocks.
    $source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew.ps1') -Raw
    $start = $source.IndexOf('# Authentication START')
    $end = $source.IndexOf('# Keep this helper identical', $start)
    $ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
    $helpers = $ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $_.Name -in 'Set-IntuneVersionDetection','Get-FormattedAppName'
    }
    $driver = Join-Path $root 'run.ps1'
    $source = $source.Substring(0,$start) + ($helpers.Extent.Text -join "`n") + "`n" + $source.Substring($end)
    $source = $source.Replace('# Handle local file upload if', @'
function UploadFileToAzureStorage {
    $fixture.staged = $args[1]
    if ($case -eq 'failure') { throw 'Fixture upload failed' }
}
# Handle local file upload if
'@)
    Set-Content -LiteralPath $driver -Value $source
    function Start-Sleep {}
    function Read-Host { 'y' }
    function Disconnect-MgGraph {}
    function Show-FilePickerDialog {
        param($Title,$Filter)
        if ($case -eq 'cancel') { return }
        if ($Title -match 'PNG') { return $logo }
        if ($case -eq 'dmg') { return $dmg }
        return $installer
    }
    function Invoke-RestMethod { [pscustomobject]@{} }
    function Invoke-WebRequest { throw 'Unexpected network request' }
    function Invoke-MgGraphRequest {
        param($Method,$Uri,$Body)
        if ($Method -eq 'GET') {
            if ($Uri -match '/mobileApps/id$') { return @{ publishingState='published'; committedContentVersion='id' } }
            if ($Uri -match '/files/id$') {
                if ($fixture.committed) { return @{ uploadState='commitFileSuccess' } }
                return @{ uploadState='azureStorageUriRequestSuccess'; azureStorageUri='fixture' }
            }
            return @{ value=@() }
        }
        $fixture.writes++
        if ($Uri -match '/commit$') { $fixture.committed = $true }
        if ($Method -eq 'PATCH') {
            $data = $Body | ConvertFrom-Json
            if ($data.largeIcon) { $fixture.icon = $data.largeIcon.value }
            else { $fixture.pre = $data.preInstallScript.scriptContent; $fixture.post = $data.postInstallScript.scriptContent }
        }
        return @{ id='id' }
    }
    $installer = Join-Path $root 'Example[1].pkg'
    $dmg = Join-Path $root 'Example.dmg'
    $logo = Join-Path $root 'logo[2].png'
    $scriptFile = Join-Path $root 'script[3].sh'
    $originals = @{$installer='installer'; "$installer.bin"='sibling'; $logo='logo'; $scriptFile='echo test'; $dmg='disk'}
    foreach ($pair in $originals.GetEnumerator()) { [IO.File]::WriteAllText($pair.Key,$pair.Value) }
    foreach ($case in 'success','failure','cancel','missing','unreadable','dmg','mixed') {
        $fixture = @{ writes=0 }
        $options = @{ LocalFile=$true; PreInstallScriptPath=$scriptFile; PostInstallScriptPath=$scriptFile }
        if ($case -eq 'missing') { $options.PreInstallScriptPath = Join-Path $root 'missing.sh' }
        if ($case -eq 'unreadable') { $options.PostInstallScriptPath = $root }
        if ($case -eq 'mixed') {
            $options.Remove('LocalFile')
            $options.Upload = @('first','second')
            $options.LocalJsonDirectory = $root
            foreach ($key in $options.Upload) {
                $filename = if ($key -eq 'first') { 'sample.pkg' } else { 'sample.dmg' }
                @{ name=$key; version='1'; fileName=$filename; url='https://example.invalid' } | ConvertTo-Json | Set-Content (Join-Path $root "$key.json")
            }
        }
        $message = ''
        try { & $driver @options 6>$null | Out-Null }
        catch { $message = $_.Exception.Message }
        if ($case -eq 'success') {
            if ($message -or $fixture.icon -ne 'bG9nbw==' -or $fixture.pre -ne 'ZWNobyB0ZXN0' -or $fixture.post -ne $fixture.pre) {
                throw "Unexpected picker upload: $message $($fixture | ConvertTo-Json)"
            }
        } elseif ($case -eq 'failure') {
            if ($message -ne 'Fixture upload failed') { throw "Missed failure: $message" }
        } elseif ($fixture.writes -or ($case -ne 'cancel' -and !$message) -or
            ($case -in 'mixed','dmg' -and $message -notmatch 'require a PKG')) { throw "Invalid dispatch for $case $message" }
        if ($fixture.staged -and (Test-Path -LiteralPath (Split-Path $fixture.staged))) { throw 'Staging leaked' }
        foreach ($pair in $originals.GetEnumerator()) {
            if ([IO.File]::ReadAllText($pair.Key) -cne $pair.Value) { throw "$case changed $($pair.Key)" }
        }
    }
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
Write-Host 'Picker file ownership and install script validation passed.'
