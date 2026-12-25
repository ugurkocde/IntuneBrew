param([string]$Scenario)
if ($Scenario) { $env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') }
$ErrorActionPreference = 'Stop'

if (!$Scenario) {
    foreach ($case in 'Probe', 'BrokenConsole', 'Redirected', 'LargeFile') {
        $start = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $start.RedirectStandardError = $true
        $start.Environment['PSModulePath'] = Join-Path $PSHOME 'Modules'
        $start.Environment['TERM'] = 'xterm-256color'
        foreach ($arg in '-NoProfile', '-NonInteractive', '-File', $PSCommandPath, $case) {
            $start.ArgumentList.Add($arg)
        }
        $child = [Diagnostics.Process]::Start($start)
        try {
            $stdout = $child.StandardOutput.ReadToEndAsync()
            $stderr = $child.StandardError.ReadToEndAsync()
            if (!$child.WaitForExit(60000)) { $child.Kill($true); throw "$case timed out" }
            if ($child.ExitCode -or $stderr.Result) { throw "$case failed: $($stdout.Result) $($stderr.Result)" }
            if ($case -eq 'Probe') { Write-Host $stdout.Result; continue }
            if ($case -eq 'LargeFile') {
                $bars = [regex]::Matches($stdout.Result, '\[[▓░]{50}\] [\d.]+% \([^)]+\)')
                if ($bars.Count -ne 384 -or !$bars[0].Value.EndsWith(' 0.3% (8 MB / 3072 MB)') -or
                    !$bars[255].Value.EndsWith(' 66.7% (2048 MB / 3072 MB)') -or
                    !$bars[383].Value.EndsWith(' 100% (3072 MB / 3072 MB)')) {
                    throw "Expected 384 progress bars through 3 GiB, got $($bars.Count)."
                }
                continue
            }
            if ($stdout.Result -match '[▓░]|\x1b\[' -or $stdout.Result -notmatch '100%' -or
                ([regex]::Matches($stdout.Result, '%')).Count -gt 11) {
                throw "Expected sparse plain progress: $($stdout.Result)"
            }
        }
        finally { $child.Dispose() }
    }
    Write-Host 'Upload progress tests passed.'
    return
}

if (Get-Module -ListAvailable Microsoft.Graph*) { throw 'Unexpected Graph module available.' }
if (![Console]::IsOutputRedirected -or ![Console]::IsErrorRedirected) { throw 'Expected redirected streams.' }
if ($Scenario -eq 'Probe') {
    $cursorFailed = $false
    foreach ($call in { [Console]::CursorTop }, { [Console]::WindowWidth }) {
        try { $null = & $call; Write-Host "$call succeeded" }
        catch { Write-Host "$call failed: $_" }
    }
    try { [Console]::SetCursorPosition(0, 0); Write-Host 'SetCursorPosition succeeded' }
    catch { $cursorFailed = $true; Write-Host "SetCursorPosition failed: $_" }
    if ($IsWindows -and !$cursorFailed) { throw 'Expected redirected SetCursorPosition to fail on Windows.' }
    return
}

class TestConsole {
    static [bool]$Broken = $false
    static [void] Write([string]$text) {}
    static [bool]$IsOutputRedirected = $false
    static [int]$WindowWidth = 80
    static [int]$CursorTop = 0
    static [int]$Calls = 0
    static [void] SetCursorPosition([int]$x, [int]$y) {
        [TestConsole]::Calls++
        if ([TestConsole]::Broken) { throw 'Console unavailable' }
    }
}

# Extract only the upload function, keeping the fixture small by scaling down its block size.
$tokens = $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$upload = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
    $n.Name -eq 'UploadFileToAzureStorage' }, $true)
$source = $upload.Extent.Text
if ($Scenario -ne 'Redirected') {
    [TestConsole]::Broken = $Scenario -eq 'BrokenConsole'
    $source = $source.Replace('[Console]', '[TestConsole]')
}
if ($Scenario -eq 'LargeFile') {
    # Preserve 8 MiB progress arithmetic but read just eight fixture bytes per logical block.
    function Get-Item { [pscustomobject]@{ Length = 3GB } }
    $source = $source.Replace('Read($blockBuffer, 0, $blockSize)', 'Read($blockBuffer, 0, 8)')
}
else { $source = $source.Replace('8 * 1024 * 1024', '8') }
. ([scriptblock]::Create($source))

$script:blocks = @()
$script:lists = 0
function Invoke-WebRequest {
    param($Uri, $Method, $Headers, $Body, $ErrorAction)
    if ($Uri -notmatch '^stub&comp=block&blockid=(.+)$') { throw "Unexpected block URI $Uri" }
    $script:lastLength = $Body.Length
    $script:blocks += [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1]))
}
function Invoke-RestMethod {
    param($Uri, $Method, $Body)
    if ($Uri -ne 'stub&comp=blocklist') { throw "Unexpected list URI $Uri" }
    $listed = foreach ($node in $Body.Root.Elements()) {
        [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($node.Value))
    }
    if (($listed -join ',') -cne ($script:blocks -join ',')) { throw 'Block list differs from sent IDs.' }
    $script:lists++
}
function Start-Sleep { throw "Unexpected retry after blocks: $script:blocks" }
function Request-RenewedSasUri { throw 'Unexpected renewal' }

$file = [IO.Path]::GetTempFileName()
try {
    $length = if ($Scenario -eq 'LargeFile') { 384 * 8 } else { 157 }
    [IO.File]::WriteAllBytes($file, [byte[]]::new($length))
    UploadFileToAzureStorage 'stub' $file
    if ($script:lastLength -ne (($length - 1) % 8 + 1)) { throw 'Incorrect final block length.' }
    $expected = 0..([Math]::Ceiling($length / 8) - 1) | ForEach-Object { $_.ToString('D6') }
    if (($script:blocks -join ',') -ne ($expected -join ',') -or $script:lists -ne 1) {
        throw "Unexpected blocks ($script:blocks) or list count ($script:lists)"
    }
    if ($Scenario -eq 'BrokenConsole' -and [TestConsole]::Calls -ne 1) { throw 'Expected one cursor attempt.' }
}
finally { Remove-Item -LiteralPath $file }
