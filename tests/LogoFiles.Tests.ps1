$env:PSModulePath = "$PSHOME/Modules"
$ErrorActionPreference = 'Stop'
$tokens = $errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$functions = foreach ($name in 'UploadFileToAzureStorage', 'Request-RenewedSasUri', 'EncryptFile', 'Add-IntuneAppLogo', 'Get-FormattedAppName', 'Set-IntuneVersionDetection') {
    $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true).Extent.Text
}
$branch = $ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('if ($LocalFile) {') }
if (@($branch).Count -ne 1) { throw 'Expected one local file branch.' }

# Run the branch in a child because it exits the process, including on success.
$fixture = @'
# Redirected Windows workers may have no console buffer for cursor operations.
class Console {
    static [int]$CursorTop
    static [int]$WindowWidth
    static [void] SetCursorPosition([int]$left, [int]$top) {}
    static [void] Write([string]$text) {}
}
$case = $args[0]
$ErrorActionPreference = $args[1]
$fileStatus = @{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'stale' }
$LocalFile = $true
$installer = Join-Path $PWD 'Über App.pkg'
$png = Join-Path $PWD 'Grün Logo.png'
function Read-Host { 'y' }
function Show-FilePickerDialog($Title, $Filter) {
    if ($Title -like '*PNG*') { return $png }
    return $installer
}
function Start-Sleep {}
function Disconnect-MgGraph {}
function Invoke-WebRequest($Uri, $OutFile, $Method, $Headers, $Body, $ErrorAction) {
    if ($Method -eq 'Put') {
        if ($Uri -notlike 'fake&comp=block&blockid=*') { throw "Wrong upload URI $Uri" }
        Confirm-Block $Body
        return
    }
    [IO.File]::WriteAllBytes($OutFile, [byte[]](9,8,7))
    if ($case -eq '404') {
        $error404 = [Exception]::new('missing')
        $error404 | Add-Member Response ([pscustomobject]@{StatusCode = [Net.HttpStatusCode]::NotFound})
        throw $error404
    }
}
function Invoke-RestMethod($Uri, $Method, $Body) {
    if ($Uri -ne 'fake&comp=blocklist') { throw 'Wrong block list URI' }
    Write-Host 'block list uploaded'
}
function Invoke-MgGraphRequest {
    [CmdletBinding()]
    param($Method, $Uri, $Body)
    $data = if ($Body) { $Body | ConvertFrom-Json }
    if ($data.largeIcon) {
        Write-Host "icon=$($data.largeIcon.type),$($data.largeIcon.value)"
        if ($case -eq 'patch') { throw 'PATCH failed' }
    }
    elseif ($Uri.EndsWith('/files')) {
        if ($case -eq 'post') {
            $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                [Exception]::new('content registration failed'), 'post', 'ConnectionError', $Uri))
        }
        $script:metadata = $data
    }
    elseif ($Uri.EndsWith('/commit')) { Write-Host 'commit requested'; $script:committed = $true }
    elseif ($Method -eq 'GET') {
        if (!$committed) {
            Write-Host 'status requested'
            $script:requests++
            if ($case -eq '403') {
                # Stop the simulation once Continue has retried twice.
                if ($script:requests -eq 3) { exit 23 }
                $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                    [Exception]::new('403 forbidden'), '403', 'PermissionDenied', $Uri))
            }
            if ($case -eq '503' -and $script:requests -eq 1) {
                $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                    [Exception]::new('503 unavailable'), '503', 'ConnectionError', $Uri))
            }
        }
        $state = if (!$committed) { 'azureStorageUriRequestSuccess' }
                 elseif ($case -eq 'commit') { 'commitFileFailed' }
                 else { 'commitFileSuccess' }
        return @{ uploadState = $state; azureStorageUri = 'fake' }
    }
    return @{ id = '1' }
}
function Confirm-Block([byte[]]$bytes) {
    $expectedDir = if ($case -eq 'collision') { [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) } else { $PWD.Path }
    if ([IO.Path]::GetDirectoryName($filepath) -ne $expectedDir -or $metadata.sizeEncrypted -ne $bytes.Length -or
        $metadata.size -ne 4 -or $metadata.name -ne 'Über App.pkg') { throw 'Wrong location or file metadata.' }
    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Key = [Convert]::FromBase64String($fileEncryptionInfo.encryptionKey)
    $aes.IV = [Convert]::FromBase64String($fileEncryptionInfo.initializationVector)
    $plain = $aes.CreateDecryptor().TransformFinalBlock($bytes, 48, $bytes.Length - 48)
    if (($plain -join ',') -ne '1,2,3,4') { throw 'Wrong upload content.' }
    Write-Host 'verified upload'
    if ($case -eq 'exit') { exit 1 }
    if ($case -eq 'upload') { throw 'simulated upload failure' }
}
# Exercise the catalog default filename separately from the picker.
$catalog = Join-Path $PWD 'catalog.pkg'
[IO.File]::WriteAllBytes($catalog, [byte[]](1,2))
$null = EncryptFile $catalog
if (![IO.File]::Exists("$catalog.bin")) { throw 'Catalog target changed.' }
Remove-Item -LiteralPath $catalog, "$catalog.bin"
Add-IntuneAppLogo '1' 'Sample' 'macOSPkgApp'
if ($case -eq 'locked') { $lock = [IO.File]::Open($installer, 'Open', 'Read', 'None') }
'@

$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$null = [IO.Directory]::CreateDirectory($root)
$workers = @()
try {
    $driver = Join-Path $root 'driver.ps1'
    $setup = @('$env:PSModulePath = "$PSHOME/Modules"') + $functions + $fixture
    Set-Content -LiteralPath $driver -Value ($setup + $branch.Extent.Text)
    # Force CreateNew to collide with the existing sibling on every platform.
    $collision = Join-Path $root 'collision.ps1'
    Set-Content -LiteralPath $collision -Value ($setup + $branch.Extent.Text.Replace('$([guid]::NewGuid()).bin', 'Über App.pkg.bin'))
    $originals = @{ 'temp_logo.png' = 'mine'; 'Über App.pkg.bin' = 'keep'; 'Grün Logo.png' = 'logo' }
    $failures = @()
    foreach ($scenario in '503', '403', '403-Stop', 'locked', 'post', 'collision', 'success', '404', 'patch', 'upload', 'exit', 'commit', '[ä]',
                          'success-Stop', 'upload-Stop', 'locked-Stop', '503-Stop') {
        $case, $mode = $scenario.Split('-')
        if (!$mode) { $mode = 'Continue' }
        $dir = Join-Path $root $scenario
        $null = [IO.Directory]::CreateDirectory($dir)
        foreach ($name in $originals.Keys) { [IO.File]::WriteAllText((Join-Path $dir $name), $originals[$name]) }
        [IO.File]::WriteAllBytes((Join-Path $dir 'Über App.pkg'), [byte[]](1,2,3,4))
        $temp = Join-Path $dir 'temp'
        $null = [IO.Directory]::CreateDirectory($temp)
        $start = [Diagnostics.ProcessStartInfo]::new()
        $start.FileName = (Get-Process -Id $PID).Path
        $start.WorkingDirectory = $dir
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        foreach ($key in 'TMPDIR', 'TMP', 'TEMP') { $start.Environment[$key] = $temp }
        $scriptPath = if ($case -eq 'collision') { $collision } else { $driver }
        foreach ($arg in '-NoProfile', '-NonInteractive', '-File', $scriptPath, $case, $mode) { $start.ArgumentList.Add($arg) }
        $process = [Diagnostics.Process]::Start($start)
        $workers += @{ Process = $process; Timer = [Diagnostics.Stopwatch]::StartNew(); Case = $case; Dir = $dir; Mode = $mode
            Output = $process.StandardOutput.ReadToEndAsync(); Error = $process.StandardError.ReadToEndAsync() }
    }
    foreach ($worker in $workers) {
        $process = $worker.Process
        $case = $worker.Case
        $dir = $worker.Dir
        $temp = Join-Path $dir 'temp'
        if (!$process.WaitForExit([int][Math]::Max(0L, 60000L - $worker.Timer.ElapsedMilliseconds))) { throw "$dir timed out" }
        $log = $worker.Output.Result + $worker.Error.Result
        $stop = $worker.Mode -eq 'Stop'
        $failed = $case -in 'upload', 'exit', 'locked', 'post', '403' -or ($case -eq '503' -and $stop)
        $expected = if ($case -eq '403' -and !$stop) { 23 } else { [int]($failed -or $case -eq 'commit') }
        $requests = [regex]::Matches($log, 'status requested').Count
        $expectedRequests = if ($stop) { 1 } elseif ($case -eq '403') { 3 } else { 2 }
        if ($process.ExitCode -ne $expected -or
            ($failed -and $log -match 'Upload completed successfully|commit requested|block list uploaded') -or
            (!$failed -and ([regex]::Matches($log, 'verified upload').Count -ne 1 -or $log -notmatch 'block list uploaded' -or $log -notmatch 'commit requested')) -or
            ($case -in '503', '403' -and ($requests -ne $expectedRequests -or $log -match 'Wrong upload URI|Requesting new upload URL')) -or
            ($case -eq '503' -and $log -notmatch '503 unavailable') -or
            ($case -eq '403' -and $log -notmatch '403 forbidden') -or
            ($case -eq 'locked' -and ($log -notmatch 'OpenRead' -or $log -match 'Encryption complete')) -or
            ($case -eq 'post' -and ($log -notmatch 'content registration failed' -or $log -match 'status requested')) -or
            ($case -eq 'commit' -and $log -notmatch 'Failed to commit file') -or
            ($case -eq 'exit' -and $log -notmatch 'verified upload') -or
            ($case -eq 'upload' -and ($log -notmatch 'simulated upload failure' -or $log -notmatch 'Failed to upload file after 3 attempts')) -or
            ($case -eq '404' -and $log -notmatch 'Status: 404') -or
            ($case -eq 'patch' -and $log -notmatch 'PATCH failed') -or
            (($log -match 'icon=image/png,CQgH') -ne ($case -ne '404')) -or
            (($log -match 'icon=image/png,bG9nbw==') -ne ($expected -eq 0))) { throw "$dir unexpected result: $log" }
        foreach ($name in $originals.Keys) {
            $path = Join-Path $dir $name
            if (![IO.File]::Exists($path) -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($path)) -cne
                [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($originals[$name]))) { $failures += "$case changed or deleted $name" }
        }
        if (([IO.File]::ReadAllBytes((Join-Path $dir 'Über App.pkg')) -join ',') -ne '1,2,3,4') { throw 'Installer changed.' }
        $extra = Get-ChildItem -LiteralPath $dir -Force -Recurse | Where-Object {
            $_.Name -notin $originals.Keys -and $_.Name -ne 'Über App.pkg' -and $_.FullName -ne $temp
        }
        if ($extra) { $failures += "$case left $($extra.Name)" }
        if ($failures) { throw ($failures -join ', ') }
    }
    Write-Host 'Logo and local file tests passed.'
}
finally {
    foreach ($worker in $workers) {
        if (!$worker.Process.HasExited) { $worker.Process.Kill($true); $worker.Process.WaitForExit() }
        $worker.Process.Dispose()
    }
    Remove-Item -LiteralPath $root -Recurse -Force
}
