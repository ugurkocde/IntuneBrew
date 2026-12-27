$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '../IntuneBrew.ps1')).Path
$root = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
$manifests = Join-Path $root 'manifests'
$other = Join-Path $root 'other'
$module = Join-Path $root 'modules/Microsoft.Graph.Authentication'
foreach ($dir in $module, $manifests, $other) { [void][IO.Directory]::CreateDirectory($dir) }
$failures = @()
Push-Location $root
try {
    @'
function Connect-MgGraph {}
function Disconnect-MgGraph {}
function Get-MgContext {
    @{ TenantId = '11111111-1111-1111-1111-111111111111'; Scopes = @('DeviceManagementApps.ReadWrite.All','Group.Read.All') }
}
function Invoke-MgGraphRequest {
    param($Method, $Uri, $Body)
    if ($env:EMPTY_INSTALLER -and $Method -ne 'GET') { Write-Host 'Graph write' }
    if ($Uri -like '*/files') {
        $script:committed = $false
        $request = $Body | ConvertFrom-Json
        if ($request.size -ne 8 -or $request.sizeEncrypted -ne 64) { Write-Host 'Invalid upload sizes' }
        if ($request.name -ceq 'fixture[1].pkg') { Write-Host 'Bracket request' }
    }
    if ($Uri -like '*/files' -and $env:FIXTURE_CASE -eq 'uploadFailure') { throw 'Fixture upload rejected' }
    if ($Uri -like '*/commit') { $script:committed = $true; return }
    if ($Uri -like '*/files/fixture') {
        if ($script:committed) { return @{ uploadState = 'commitFileSuccess'; isCommitted = $true } }
        return @{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'https://127.0.0.1/upload' }
    }
    if ($Method -eq 'GET') { return @{ value = @() } }
    return @{ id = 'fixture' }
}
'@ | Set-Content (Join-Path $module 'Microsoft.Graph.Authentication.psm1')
    $foreign = Join-Path $root 'foreign.ps1'
    @'
param($OutFile)
$dir = Split-Path $OutFile
$nested = [IO.Directory]::CreateDirectory((Join-Path $dir 'nested'))
[IO.File]::WriteAllText((Join-Path $nested.FullName 'inside'), 'nested bytes')
$file = Join-Path $dir 'keep'
[IO.File]::WriteAllText($file, 'foreign bytes')
$null = [IO.File]::CreateSymbolicLink((Join-Path $dir 'link'), 'keep')
'@ | Set-Content $foreign
    function Assert-ForeignItems($case, $log) {
        $dirs = @(Get-ChildItem -Force -Filter 'IntuneBrew-*')
        if ($dirs.Count -ne 1) { $script:failures += "$case expected one retained folder"; return }
        $dir = $dirs[0].FullName
        $file = Join-Path $dir 'keep'
        $link = [IO.FileInfo]::new((Join-Path $dir 'link'))
        $warning = 'Could not remove .*?' + [regex]::Escape($dirs[0].Name + '. Remaining items were left in place. The folder is not empty.')
        if (@(Get-ChildItem -LiteralPath $dir -Force).Count -ne 3 -or
            @(Get-ChildItem -LiteralPath (Join-Path $dir 'nested') -Force).Count -ne 1 -or
            $link.LinkTarget -cne 'keep' -or
            [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($file)) -cne 'foreign bytes' -or
            [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes((Join-Path $dir 'nested/inside'))) -cne 'nested bytes' -or
            [regex]::Matches(($log -replace '[\r\n]', ''), $warning).Count -ne 1) {
            $script:failures += "$case changed foreign items, leaked files or missed warning"
        }
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
    $driver = Join-Path $root 'driver.ps1'
    @'
param($Source)
# Redirected Windows runners have no cursor. Keep the real upload and file stream.
class Console {
    static [bool] $IsOutputRedirected = $true
    static [int] $CursorTop = 0
    static [int] $WindowWidth = 80
    static [void] SetCursorPosition([int]$left, [int]$top) {}
    static [void] Write([string]$text) {}
}
$ErrorActionPreference = 'Stop'
$env:PSModulePath = (Join-Path $PSScriptRoot 'modules') + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
$expected = Join-Path $PSScriptRoot 'modules/Microsoft.Graph.Authentication/Microsoft.Graph.Authentication.psm1'
$available = @(Get-Module -ListAvailable -Name Microsoft.Graph*)
if ((Get-Module Microsoft.Graph*) -or $available.Count -ne 1 -or $available[0].Path -ne $expected) {
    throw 'Expected only the test Graph module to be available.'
}
Import-Module $expected
if ((Get-Module Microsoft.Graph.Authentication).Path -ne $expected -or
    (Get-Command Connect-MgGraph).Module.Path -ne $expected) { throw 'Stand-in missing.' }
function Start-Sleep {}
function Invoke-RestMethod { [pscustomobject]@{} }
function Invoke-WebRequest {
    param($Uri, $Method, $OutFile, $Body)
    if ($Method -eq 'Put') {
        if ($Uri -like '*comp=block&*') {
            if ($fileSize -ne 64 -or [Convert]::ToBase64String($Body) -cne [Convert]::ToBase64String([IO.File]::ReadAllBytes($filepath))) {
                throw 'Incomplete upload'
            }
            Write-Host "Complete block in $([IO.Path]::GetDirectoryName($filepath))"
        }
        return
    }
    if ($Uri -eq 'https://127.0.0.1/installer') {
        if ($env:EMPTY_INSTALLER) { return }
        [IO.File]::WriteAllText($OutFile, 'original')
        $leaf = [IO.Path]::GetFileName($OutFile)
        if ($leaf -eq 'link.pkg') { $null = [IO.File]::CreateSymbolicLink("$OutFile.bin", $env:FIXTURE_ORIGINAL) }
        elseif ($leaf -eq 'foreign.pkg') { [IO.File]::WriteAllText("$OutFile.bin", 'keep') }
        elseif ($env:FIXTURE_CASE -in 'rename','uploadFailure') {
            & (Join-Path $PSScriptRoot 'foreign.ps1') $OutFile
        }
        return
    }
    throw 'Offline fixture'
}
$options = @{ NonInteractive = $true; ConfigFile = Join-Path $PSScriptRoot 'config.json'; LocalJsonDirectory = Join-Path $PSScriptRoot 'manifests' }
if ($env:FIXTURE_CASE -eq 'https') {
    $env:EMPTY_INSTALLER = '1'
    function Read-Host($Prompt) {
        Write-Host 'Unexpected prompt'
        if ($Prompt) { return 'y' }
        return 'n'
    }
    $empty = Join-Path $PSScriptRoot 'empty.pkg'
    [IO.File]::WriteAllBytes($empty, @())
    $manifest = @{ name = 'Empty'; bundleId = 'test.empty'; version = '1'; fileName = 'empty.pkg'
        url = [uri]::new($empty, [UriKind]::Absolute).AbsoluteUri; sha = (Get-FileHash -LiteralPath $empty).Hash }
    $picker = Join-Path $PSScriptRoot 'picker.ps1'
    (Get-Content -LiteralPath $Source -Raw).Replace('$localFilePath = Show-FilePickerDialog', '$localFilePath = $empty #') | Set-Content $picker
    $failed = @()
    foreach ($emptyCase in 'picker','file','download','wrong','missing') {
        $scriptPath = $Source
        $params = @{ ConfigFile = $options.ConfigFile }
        if ($emptyCase -eq 'picker') {
            $scriptPath = $picker
            $params.LocalFile = $true
        }
        else {
            if ($emptyCase -ne 'file') { $manifest.url = 'https://127.0.0.1/installer' }
            if ($emptyCase -eq 'wrong') { $manifest.sha = '0' * 64 }
            if ($emptyCase -eq 'missing') { $manifest.Remove('sha') }
            $manifest | ConvertTo-Json | Set-Content (Join-Path $options.LocalJsonDirectory 'empty.json')
            $params += @{ Upload = 'empty'; LocalJsonDirectory = $options.LocalJsonDirectory; NonInteractive = $emptyCase -eq 'file' }
        }
        $LASTEXITCODE = 0
        $result = & $scriptPath @params 6>&1 | Out-String
        if ($LASTEXITCODE -ne 1 -or $result -notmatch 'empty\.pkg.*is empty' -or
            $result -match 'Graph write|Unexpected prompt' -or (Get-Item -LiteralPath $empty).Length -ne 0 -or
            (Get-ChildItem -Force -Filter 'IntuneBrew-*')) {
            $failed += "$emptyCase (exit $LASTEXITCODE)"
        }
    }
    $LASTEXITCODE = 0
    $env:EMPTY_INSTALLER = $null
    if ($failed) { throw "Empty installer checks failed: $failed" }
}
if ($env:FIXTURE_CASE -eq 'missing') {
    foreach ($hashCase in 'correct','wrong') {
        $result = & $Source -Upload $hashCase @options 6>&1 | Out-String
        if ($LASTEXITCODE -ne 1 -or $result -notmatch 'Processing: Fixture' -or $result -notmatch 'local installer.*file://' -or
            $result -match 'App created successfully' -or [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($env:FIXTURE_ORIGINAL)) -cne 'original' -or
            (Get-ChildItem -Force -Filter 'IntuneBrew-*') -or (Get-ChildItem -Filter '*.bin')) {
            Write-Host "Unexpected result for raw path with $hashCase hash. $result"
            exit 2
        }
    }
}
if ($env:FIXTURE_CASE -eq 'uploadFailure') {
    foreach ($kind in 'link','foreign') {
        & $Source -Upload $kind,fixture @options
        Write-Host "$kind exit $LASTEXITCODE"
    }
}
& $Source -Upload fixture @options
exit $LASTEXITCODE
'@ | Set-Content $driver
    @{ tenantId = '11111111-1111-1111-1111-111111111111'; appId = 'fixture'; clientSecret = 'fixture' } | ConvertTo-Json | Set-Content config.json
    $installer = Join-Path $root 'fixture.pkg'
    $fileUri = [uri]::new($installer, [UriKind]::Absolute).AbsoluteUri
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = [Environment]::ProcessPath
    $start.Environment['FIXTURE_ORIGINAL'] = $installer
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.Environment['PSModulePath'] = (Join-Path $root 'modules') + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
    foreach ($arg in '-NoProfile','-NonInteractive','-File',$driver,$source) { $start.ArgumentList.Add($arg) }
    function Get-FixtureSnapshot {
        foreach ($entry in Get-ChildItem -LiteralPath $root -Force -Recurse -File | Sort-Object FullName) {
            $entry.FullName + (Get-FileHash -LiteralPath $entry.FullName).Hash
        }
    }
    foreach ($cwd in $root, $other) {
        foreach ($case in 'correct','wrong','missing','file','https','uploadFailure','rename') {
            if ($cwd -eq $other -and $case -in 'https','uploadFailure','rename') { continue }
            [IO.File]::WriteAllText($installer, 'original')
            $sha = (Get-FileHash -LiteralPath $installer).Hash
            $manifest = @{ name = 'Fixture'; bundleId = 'test.fixture'; version = '1.0'; fileName = 'fixture.pkg'; url = $installer; sha = $sha }
            if ($case -eq 'wrong') { $manifest.sha = '0' * 64 }
            if ($case -in 'correct','wrong') {
                $manifest | ConvertTo-Json | Set-Content (Join-Path $manifests "$case.json")
                continue
            }
            if ($case -eq 'missing') { $manifest.Remove('sha') }
            if ($case -eq 'file') { $manifest.url = $fileUri -replace '^file:', 'FILE:' }
            if ($case -in 'https','uploadFailure','rename') { $manifest.url = 'https://127.0.0.1/installer' }
            if ($case -eq 'rename') { $manifest.name = 'Fixture/Test'; $manifest.fileName = 'download' }
            if ($case -in 'https','file') { $manifest.fileName = 'fixture[1].pkg' }
            if ($case -eq 'uploadFailure') {
                foreach ($kind in 'link','foreign') {
                    $extra = $manifest.Clone()
                    $extra.name = $kind
                    $extra.bundleId = "test.$kind"
                    $extra.fileName = "$kind.pkg"
                    $extra | ConvertTo-Json | Set-Content (Join-Path $manifests "$kind.json")
                }
            }
            $manifest | ConvertTo-Json | Set-Content (Join-Path $manifests 'fixture.json')
            $working = if ($case -eq 'https') { [IO.Directory]::CreateDirectory((Join-Path $cwd 'we[i]rd')).FullName } else { $cwd }
            Set-Location -LiteralPath $working
            $start.WorkingDirectory = $working
            $start.Environment['FIXTURE_CASE'] = $case
            if ($case -eq 'uploadFailure') { $before = Get-FixtureSnapshot }
            $child = [Diagnostics.Process]::Start($start)
            try {
                $stdout = $child.StandardOutput.ReadToEndAsync()
                $stderr = $child.StandardError.ReadToEndAsync()
                $timedOut = !$child.WaitForExit(60000)
                if ($timedOut) { $child.Kill($true); $child.WaitForExit() }
                $log = $stdout.Result + [Environment]::NewLine + $stderr.Result
                $code = $child.ExitCode
            }
            finally { $child.Dispose() }
            $intact = [IO.File]::Exists($installer) -and (Get-FileHash -LiteralPath $installer).Hash -eq $sha
            if ($case -eq 'uploadFailure') {
                if ([regex]::Matches($log, 'Processing: Fixture').Count -ne 1) { $failures += 'Continued after noninteractive failure' }
                foreach ($kind in 'link','foreign') {
                    $bins = @(Get-ChildItem -Directory -Filter 'IntuneBrew-*' | Get-ChildItem -Filter "$kind.pkg.bin")
                    if ($bins.Count -ne 1 -or $log -notmatch "$kind exit 1" -or
                        $log -notmatch "Upload failed for $kind .*Cannot create encrypted installer .*$kind\.pkg\.bin" -or
                        @($bins[0].Directory.GetFileSystemInfos()).Count -ne 1 -or
                        ($kind -eq 'link' -and $bins[0].LinkTarget -cne $installer) -or
                        ($kind -eq 'foreign' -and [IO.File]::ReadAllText($bins[0].FullName) -cne 'keep')) {
                        $failures += "Existing $kind was not protected"
                    }
                    foreach ($bin in $bins) { Remove-Item -LiteralPath $bin.DirectoryName -Recurse -Force }
                }
            }
            if ($log -match 'Invalid upload sizes') { $failures += "Incorrect request sizes for $case" }
            if ($case -in 'https','file' -and ($log -notmatch 'Complete block in ([^\r\n]+)' -or [IO.Directory]::Exists($Matches[1]))) {
                $failures += "Upload missing or staging directory leaked for $case"
            }
            $accepted = $code -eq 0 -and $log -match 'All operations completed successfully'
            $refused = $code -eq 1 -and $log -match 'local installer.*file://' -and $log -notmatch 'App created successfully'
            $ok = switch ($case) {
                'uploadFailure' { $code -eq 1 -and $log -match 'Fixture upload rejected' }
                'rename' { $accepted -and $log -match 'Fixture-Test.dmg' }
                'https' { $accepted -and $log -match 'Bracket request' }
                'file' { $accepted -and $log -match 'Bracket request' }
                default { $refused }
            }
            if ($case -in 'rename','uploadFailure') { Assert-ForeignItems $case $log }
            if ($case -eq 'uploadFailure' -and (Compare-Object $before (Get-FixtureSnapshot) -CaseSensitive)) {
                $failures += 'Fixture files changed outside staging'
            }
            if ($timedOut -or $log -notmatch 'Processing: Fixture' -or !$intact -or !$ok -or
                (Get-ChildItem -Force -Filter 'IntuneBrew-*') -or (Get-ChildItem -Filter '*.bin')) {
                $location = if ($cwd -eq $root) { 'installer folder' } else { 'other folder' }
                $status = if ($timedOut) { 'timeout' } else { "exit $code" }
                $failures += "$case in $location ($status, original intact $intact)"
                Write-Host $failures[-1]
                $tail = ($log.TrimEnd() -split '\r?\n' | Select-Object -Last 60) -join [Environment]::NewLine
                Write-Host $tail.Replace($source, 'IntuneBrew.ps1').Replace($root, '<fixture>').Replace([IO.Path]::GetTempPath(), '<temp>/')
            }
        }
    }

    $tokens = $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
    foreach ($name in 'EncryptFile','New-InstallerFile','Get-AppFile','Remove-LocalAppFile','Get-DownloadedAppFile','Get-LocalAppFile','New-LocalUploadInfo') {
        $definition = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
        if (!$definition) { continue }
        # Replace static .NET factories only in the isolated function under test.
        $body = $definition.Extent.Text.Replace('[System.Net.WebRequest]::Create($url)', '(New-FixtureRequest)')
        $body = $body.Replace('[System.Net.HttpWebRequest]::Create($url)', '(New-FixtureRequest)')
        $body = $body.Replace('New-Object System.Net.WebClient', 'New-FixtureClient')
        if ($body -match '(?im)^[^#\r\n]*System\.Net\.(Http)?Web(Request|Client)\b') { throw 'Unstubbed download' }
        # Simulate cloud placeholders without changing the underlying files.
        if ($name -eq 'Remove-LocalAppFile') {
            $body = $body -replace '(\$\w+)\.Attributes', '(Get-FixtureAttributes $1)'
        }
        Invoke-Expression $body
    }
    function Get-FixtureAttributes($entry) {
        if ($cloud) { return $entry.Attributes -bor [IO.FileAttributes]::ReparsePoint }
        return $entry.Attributes
    }
    $NonInteractive = $true
    $url = 'https://127.0.0.1/installer'
    $attempt = 1
    $headerName = 'header.pkg'
    $colonName = 'My 1:2.pkg'
    $calls = 0
    function Invoke-WebRequest {
        param($Uri, $OutFile)
        $script:calls++
        if ($injectForeign) { & $foreign $OutFile }
        if ($collision) {
            $script:occupied = Join-Path (Split-Path $OutFile) $collision
            [IO.File]::WriteAllText($occupied, 'keep')
        }
        if ($attempt -gt 1 -and $Uri -eq $url) {
            [IO.File]::WriteAllText($OutFile, 'partial')
            throw 'First attempt failed'
        }
        if ($Uri -ne $url -and $Uri -ne 'https://127.0.0.1/next') { $script:unsafeRequest = $true; throw 'Unexpected target' }
        if ((Split-Path $OutFile -Leaf) -in 'download.pkg','.hidden.pkg','fixture.pkg',$colonName,'Eclipse-IDE-for-C-C++-Developers-4.42.dmg') { [IO.File]::WriteAllText($OutFile, 'original') }
    }
    function New-FixtureRequest {
        $request = [pscustomobject]@{ AllowAutoRedirect = $false; Method = ''; Timeout = 0 }
        $request | Add-Member ScriptMethod AddRange {}
        $request | Add-Member ScriptMethod GetResponse {
            if (!$this.AllowAutoRedirect -and $attempt -ge 3) { throw 'Second attempt failed' }
            $response = [pscustomobject]@{ StatusCode = 'Found'; Headers = @{ 'Content-Disposition' = ('attachment; filename="{0}"' -f $headerName) } }
            $response | Add-Member ScriptMethod GetResponseHeader { return $redirect }
            $response | Add-Member ScriptMethod Close {}
            return $response
        }
        return $request
    }
    function New-FixtureClient {
        $client = [pscustomobject]@{}
        $client | Add-Member ScriptMethod DownloadFile {
            param($address, $path)
            $script:calls++
            $script:temporaryDirectory = Split-Path $path
            [IO.File]::WriteAllText($path, 'original')
            if ($attempt -eq 4) { throw 'Third attempt failed' }
        }
        $client | Add-Member ScriptMethod Dispose {}
        $client | Add-Member ScriptMethod OpenRead {
            param($address)
            $script:calls++
            $script:temporaryDirectory = Split-Path $tempFile
            if ($attempt -eq 4) { throw 'Third attempt failed' }
            return [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes('original'))
        }
        return $client
    }
    $tiny = Join-Path $root 'tiny.pkg'
    [IO.File]::WriteAllBytes($tiny, @())
    $message = ''
    try { New-LocalUploadInfo -Path $tiny -Name 'Tiny' -Version '1' -BundleId 'test.tiny' | Out-Null }
    catch { $message = "$_" }
    if ($message -notmatch 'tiny\.pkg.*is empty' -or (Get-Item -LiteralPath $tiny).Length -ne 0) {
        $failures += 'Empty LocalFilePath was not rejected before sign-in'
    }
    [IO.File]::WriteAllBytes($tiny, @(1))
    $info = New-LocalUploadInfo -Path $tiny -Name 'Tiny' -Version '1' -BundleId 'test.tiny'
    $copy = Get-AppFile $info.url $info.fileName $info.sha $root
    if ((Get-Item -LiteralPath $copy).Length -ne 1) { $failures += 'One-byte installer changed' }
    Remove-LocalAppFile $copy
    # Run picker validation up to the first metadata prompt.
    $pickerCheck = Join-Path $root 'check-picker.ps1'
    $startPicker = $ast.Extent.Text.IndexOf('$localFilePath = Show-FilePickerDialog')
    $endPicker = $ast.Extent.Text.IndexOf('$originalAppDisplayName = Read-Host', $startPicker)
    $ast.Extent.Text.Substring($startPicker, $endPicker - $startPicker) + 'exit 0' | Set-Content $pickerCheck
    function Test-InstallerLink($path, $emptyTarget, $windowsEntry) {
        function Show-FilePickerDialog { $path }
        if ($windowsEntry) {
            # Windows reports zero for the link itself even when its target has data.
            function Get-Item($LiteralPath) {
                Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath |
                    Select-Object *, @{ Name = 'Length'; Expression = { 0 } } -ExcludeProperty Length
            }
        }
        $message = ''
        try { $null = New-LocalUploadInfo -Path $path -Name 'Tiny' -Version '1' -BundleId 'test.tiny' }
        catch { $message = "$_" }
        $result = & $pickerCheck 6>&1 | Out-String
        $expected = [regex]::Escape([IO.Path]::GetFileName($path)) + '.*is empty'
        if ($emptyTarget) {
            if ($message -notmatch $expected) { $script:failures += 'Empty link passed LocalFilePath' }
            if ($LASTEXITCODE -ne 1 -or $result -notmatch $expected) { $script:failures += 'Empty link passed picker' }
        }
        else {
            if ($message) { $script:failures += "LocalFilePath rejected content (Windows entry $windowsEntry): $message" }
            if ($LASTEXITCODE -ne 0) { $script:failures += "Picker rejected content (Windows entry $windowsEntry): $result" }
        }
    }
    Test-InstallerLink $tiny $false $true
    $linkPath = Join-Path $root 'linked.pkg'
    try { $null = [IO.File]::CreateSymbolicLink($linkPath, $tiny) }
    catch {
        if (!$IsWindows -or ($_.Exception.GetBaseException().HResult -band 0xffff) -notin 5,1314) { throw }
        Write-Warning 'Skipping real installer links because Windows denied link creation.'
    }
    if ([IO.File]::Exists($linkPath)) {
        Test-InstallerLink $linkPath $false $false
        [IO.File]::WriteAllBytes($tiny, @())
        Test-InstallerLink $linkPath $true $false
    }
    try {
        $copy = Get-AppFile $url '.hidden.pkg' $sha
        Remove-LocalAppFile $copy
    }
    catch { $failures += "Dot-prefixed download failed: $_" }
    foreach ($bad in '',$null,'  ','./fixture.pkg','C:\fixture.pkg','\\server\share\fixture.pkg','http://127.0.0.1','ftp://127.0.0.1','data:,abc','https://'," $url"," $fileUri") {
        $calls = 0
        $message = ''
        try { Get-AppFile $bad 'bad.pkg' $sha $root | Out-Null } catch { $message = "$_" }
        if ($calls -or $message -notmatch 'local installer.*file://') { $failures += "Invalid source reached download or lacked guidance: '$bad'" }
    }
    foreach ($bad in '/escaped.pkg','folder/../escaped.pkg','../escaped.pkg','..\escaped.pkg','..','.','?query') {
        $calls = 0
        try { Get-AppFile $url $bad $sha | Out-Null; $failures += "Accepted filename $bad" } catch {}
        if ($calls) { $failures += "Attempted download with filename $bad" }
    }
    $copy = Get-AppFile 'FILE://./fixture.pkg' 'fixture.pkg' $sha $root
    Remove-LocalAppFile $copy
    [IO.File]::WriteAllText("$installer.bin", 'keep')
    try { EncryptFile $installer | Out-Null; $failures += 'Encrypted over an existing file' } catch {}
    if ([IO.File]::ReadAllText("$installer.bin") -cne 'keep') { $failures += 'Existing encryption target changed' }
    [IO.File]::Delete("$installer.bin")
    $copy = Get-AppFile $url 'fixture.pkg' $sha
    [IO.File]::Delete($copy)
    try { EncryptFile $copy $copy | Out-Null; $failures += 'Encrypted missing source' } catch {}
    Remove-LocalAppFile $copy
    if ([IO.Directory]::Exists((Split-Path $copy))) { $failures += 'Incomplete encrypted file leaked' }
    $copy = Get-AppFile 'FILE://./fixture.pkg' 'fixture.pkg' $sha $root
    $localDir = Split-Path $copy
    $null = EncryptFile $copy $copy
    [IO.File]::Delete("$copy.bin")
    $null = [IO.File]::CreateSymbolicLink("$copy.bin", $installer)
    Remove-LocalAppFile $copy 3> local-warning.txt
    if ([IO.FileInfo]::new("$copy.bin").LinkTarget -cne $installer -or [IO.File]::Exists($copy) -or
        (Get-FileHash -LiteralPath $installer).Hash -ne $sha -or !(Get-Content local-warning.txt -Raw).Contains($localDir)) {
        $failures += 'Local cleanup followed or removed a link'
    }
    if (Test-Path -LiteralPath $localDir) { Remove-Item -LiteralPath $localDir -Recurse -Force }
    if ($IsWindows) {
        foreach ($name in 'C:escaped.pkg', $colonName) {
            $calls = 0
            try { Get-AppFile $url $name $sha | Out-Null; $failures += "Accepted Windows download $name" } catch {}
            if ($calls) { $failures += "Attempted Windows download $name" }
            $message = ''
            try { Get-AppFile $fileUri $name $sha $root | Out-Null } catch { $message = "$_" }
            if ($message -notmatch 'basename') { $failures += "Missing Windows local filename check for $name" }
        }
    }
    else {
        $colonPath = Join-Path $root $colonName
        [IO.File]::WriteAllText($colonPath, 'original')
        $info = New-LocalUploadInfo -Path $colonPath -Name Fixture -Version 1 -BundleId test.fixture
        foreach ($address in $info.url, $url) {
            $copy = Get-AppFile $address $info.fileName $info.sha $info.localManifestDirectory
            if ((Split-Path $copy -Leaf) -ne $colonName) { throw "Colon lost in $address" }
            Remove-LocalAppFile $copy
        }
    }
    $rename = $ast.Find({
        param($n)
        $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text.StartsWith('$fileName -eq "download"')
    }, $true)
    $app = @{ Name = 'Download' }
    $appInfo = @{ fileName = 'download.pkg' }
    foreach ($address in $url, $fileUri) {
        $appFilePath = Get-AppFile $address 'download.pkg' $sha $root
        $localInstallerCopy = $appFilePath
        $folder = Split-Path $appFilePath
        $fileName = 'download'
        $fileExtension = '.pkg'
        try {
            Invoke-Expression $rename.Extent.Text
            $null = EncryptFile $appFilePath $localInstallerCopy
            $names = @(Get-ChildItem -LiteralPath $folder -Force -Name)
            $tracked = $script:LocalInstallerDirectories[$localInstallerCopy]
            if ($names.Count -ne 2 -or $names -cnotcontains 'Download.pkg' -or $names -cnotcontains 'Download.pkg.bin' -or
                $tracked.Count -ne 2 -or !$tracked.ContainsKey($appFilePath) -or !$tracked.ContainsKey("$appFilePath.bin") -or
                (Get-FileHash -LiteralPath $appFilePath).Hash -ne $sha) { throw 'Incorrect filenames or ownership' }
        }
        catch { $failures += "Case-only rename for $address failed: $_" }
        finally { Remove-LocalAppFile $localInstallerCopy }
        if (Test-Path -LiteralPath $folder) { $failures += 'Case-only rename leaked files' }
    }
    $cloud = $true
    $copy = Get-AppFile $url 'fixture.pkg' $sha
    Remove-LocalAppFile $copy
    $cloud = $false
    if (Test-Path -LiteralPath (Split-Path $copy)) {
        $failures += 'Cloud placeholder files or directory leaked'
        Remove-Item -LiteralPath (Split-Path $copy) -Recurse -Force
    }
    $copy = Get-AppFile $url 'fixture.pkg' $sha
    $folder = Split-Path $copy
    $null = EncryptFile $copy $copy
    $target = Join-Path $root 'link-target'
    [IO.Directory]::Move($folder, $target)
    $null = [IO.Directory]::CreateSymbolicLink($folder, $target)
    Remove-LocalAppFile $copy 3> linked-warning.txt
    if ([IO.DirectoryInfo]::new($folder).LinkTarget -cne $target -or
        (Get-FileHash -LiteralPath $copy).Hash -ne $sha -or ![IO.File]::Exists("$copy.bin") -or
        (Get-Content linked-warning.txt -Raw) -notmatch 'folder is a link') { $failures += 'Linked folder was not protected' }
    [IO.Directory]::Delete($folder)
    $copy = Get-AppFile $url 'fixture.pkg' $sha
    & {
        function Remove-Item { throw 'Fixture file in use.' }
        Remove-LocalAppFile $copy 3> in-use.txt
    }
    if ((Get-Content in-use.txt -Raw) -notmatch 'Remaining items were left in place. Fixture file in use.') {
        $failures += 'Cleanup warning omitted the deletion error'
    }
    Remove-Item -LiteralPath (Split-Path $copy) -Recurse -Force
    $attempt = 2
    foreach ($redirect in $fileUri,'ftp://127.0.0.1') {
        $unsafeRequest = $false
        $message = ''
        try { Get-AppFile $url 'redirect.pkg' $sha | Out-Null } catch { $message = "$_" }
        if ($unsafeRequest -or $message -notmatch 'redirect.*HTTPS' -or (Get-ChildItem -Force -Filter 'IntuneBrew-*')) { $failures += "Unsafe redirect: $redirect" }
    }
    $redirect = '/next'
    $existing = Join-Path $other 'fixture.pkg'
    [IO.File]::WriteAllText($existing, 'keep')
    $directories = @()
    foreach ($attempt in 1,2,3,4) {
        $calls = 0
        $message = ''
        try {
            $copy = Get-AppFile ($url -replace '^https:', 'HTTPS:') 'fixture.pkg?query' $sha
            $folder = Split-Path $copy
            if ($folder -in $directories) { $failures += 'Download folder reused' }
            $directories += $folder
            if ($attempt -eq 3 -and $temporaryDirectory -ne $folder) { $failures += 'Temporary file outside download folder' }
            $leaf = if ($attempt -eq 3) { 'header.pkg' } else { 'fixture.pkg' }
            if ((Split-Path $copy -Leaf) -ne $leaf -or (Split-Path (Split-Path $copy)) -ne $other -or
                (Get-FileHash -LiteralPath $copy).Hash -ne $sha -or $calls -ne [Math]::Min(2,$attempt)) {
                $failures += "Unexpected download on attempt $attempt"
            }
            $null = EncryptFile $copy $copy
            Remove-LocalAppFile $copy
        } catch { $message = "$_" }
        if (($attempt -le 3 -and $message) -or ($attempt -eq 4 -and $message -notmatch 'Third attempt failed')) {
            $failures += "Attempt $attempt failed: $message"
        }
        if ([IO.File]::ReadAllText($existing) -ne 'keep' -or (Get-ChildItem -Force -Filter 'IntuneBrew-*')) {
            $failures += "Existing file changed or staging directory leaked on attempt $attempt"
        }
    }
    $attempt = 3
    # The header parser strips wrapping single quotes, leaving an empty name here.
    foreach ($headerName in "''", 'trailing.', $colonName) {
        $copy = Get-AppFile $url 'fixture.pkg' $sha
        $expected = if ($headerName -eq $colonName -and !$IsWindows) { $colonName } else { 'raycast.dmg' }
        if ((Split-Path $copy -Leaf) -cne $expected) { $failures += "Unsafe or unexpected header filename: $headerName" }
        Remove-LocalAppFile $copy
    }
    $cloud = $true
    $headerName = 'Fixture.pkg'
    try {
        $copy = Get-AppFile $url 'fixture.pkg' $sha
        if ((Get-Item -LiteralPath $copy).Name -cne $headerName) { $failures += 'Header case lost' }
        Remove-LocalAppFile $copy
    }
    catch { $failures += "Cloud header rename failed: $_" }
    finally { $cloud = $false }
    foreach ($dir in Get-ChildItem -Force -Filter 'IntuneBrew-*') {
        $failures += 'Cloud header cleanup leaked files'
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
    $attempt = 1
    foreach ($hash in '', ('0' * 64)) {
        $message = ''
        try { Get-AppFile $url 'fixture.pkg' $hash | Out-Null } catch { $message = "$_" }
        if ($message -notmatch 'No hash provided|Security validation failed' -or ![IO.File]::Exists($existing) -or
            [IO.File]::ReadAllText($existing) -ne 'keep' -or (Get-ChildItem -Force -Filter 'IntuneBrew-*')) {
            $failures += 'Checksum rejection did not preserve the existing file or clean up'
        }
    }
    $headerName = 'header.pkg'
    foreach ($collision in 'fixture.pkg.bin','header.pkg') {
        $attempt = if ($collision -eq 'header.pkg') { 3 } else { 1 }
        $rejected = $false
        $copy = $null
        try {
            $copy = Get-AppFile $url 'fixture.pkg' $sha
            $null = EncryptFile $copy $copy
        }
        catch { $rejected = $true }
        finally { Remove-LocalAppFile $copy }
        $folder = Split-Path $occupied
        if (!$rejected -or ![IO.File]::Exists($occupied) -or [IO.File]::ReadAllText($occupied) -cne 'keep' -or
            @(Get-ChildItem -LiteralPath $folder -Force).Count -ne 1) { $failures += "Collision with $collision" }
        if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Force -Recurse }
    }
    $collision = $null
    $attempt = 1
    $injectForeign = $true
    $message = ''
    try { Get-AppFile $url 'fixture.pkg' ('0' * 64) 3> warnings.txt | Out-Null } catch { $message = "$_" }
    $injectForeign = $false
    if ($message -notmatch 'Security validation failed') { $failures += 'Expected checksum rejection' }
    Assert-ForeignItems 'checksum' (Get-Content warnings.txt -Raw)
    try {
        $copy = Get-AppFile $url 'Eclipse-IDE-for-C/C++-Developers-4.42.dmg' $sha
        if ((Split-Path $copy -Leaf) -ne 'Eclipse-IDE-for-C-C++-Developers-4.42.dmg') { throw 'Catalog filename was not flattened.' }
        Remove-LocalAppFile $copy
    } catch { $failures += "Catalog slash: $_" }
    if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
    Write-Host 'Installer source tests passed.'
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $root -Recurse -Force
}
