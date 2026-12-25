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
    @{ TenantId = '73c3d6c6-b990-44c9-b919-dfcaf9626d89'; Scopes = @('DeviceManagementApps.ReadWrite.All','Group.Read.All') }
}
function Invoke-MgGraphRequest {
    param($Method, $Uri)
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
    param($Uri, $Method, $OutFile)
    if ($Method -eq 'Put') { return }
    if ($Uri -eq 'https://127.0.0.1/installer') {
        [IO.File]::WriteAllText($OutFile, 'original')
        if ($env:FIXTURE_CASE -in 'rename','uploadFailure') { & (Join-Path $PSScriptRoot 'foreign.ps1') $OutFile }
        return
    }
    throw 'Offline fixture'
}
& $Source -Upload fixture -NonInteractive -ConfigFile (Join-Path $PSScriptRoot 'config.json') -LocalJsonDirectory (Join-Path $PSScriptRoot 'manifests')
exit $LASTEXITCODE
'@ | Set-Content $driver
    @{ tenantId = '73c3d6c6-b990-44c9-b919-dfcaf9626d89'; appId = 'fixture'; clientSecret = 'fixture' } | ConvertTo-Json | Set-Content config.json
    $installer = Join-Path $root 'fixture.pkg'
    $fileUri = [uri]::new($installer, [UriKind]::Absolute).AbsoluteUri
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = [Environment]::ProcessPath
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $start.Environment['PSModulePath'] = (Join-Path $root 'modules') + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
    foreach ($arg in '-NoProfile','-NonInteractive','-File',$driver,$source) { $start.ArgumentList.Add($arg) }
    foreach ($cwd in $root, $other) {
        foreach ($case in 'correct','wrong','missing','file','https','uploadFailure','rename') {
            if ($cwd -eq $other -and $case -in 'https','uploadFailure','rename') { continue }
            [IO.File]::WriteAllText($installer, 'original')
            $sha = (Get-FileHash -LiteralPath $installer).Hash
            $manifest = @{ name = 'Fixture'; bundleId = 'test.fixture'; version = '1.0'; fileName = 'fixture.pkg'; url = $installer; sha = $sha }
            if ($case -eq 'wrong') { $manifest.sha = '0' * 64 }
            if ($case -eq 'missing') { $manifest.Remove('sha') }
            if ($case -eq 'file') { $manifest.url = $fileUri -replace '^file:', 'FILE:' }
            if ($case -in 'https','uploadFailure','rename') { $manifest.url = 'https://127.0.0.1/installer' }
            if ($case -eq 'rename') { $manifest.name = 'Fixture/Test'; $manifest.fileName = 'download' }
            $manifest | ConvertTo-Json | Set-Content (Join-Path $manifests 'fixture.json')
            Set-Location $cwd
            $start.WorkingDirectory = $cwd
            $start.Environment['FIXTURE_CASE'] = $case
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
            $accepted = $code -eq 0 -and $log -match 'All operations completed successfully'
            $refused = $code -eq 1 -and $log -match 'local installer.*file://' -and $log -notmatch 'App created successfully'
            $ok = switch ($case) {
                'uploadFailure' { $code -eq 1 -and $log -match 'Fixture upload rejected' }
                'rename' { $accepted -and $log -match 'Fixture-Test.dmg' }
                'https' { $accepted }
                'file' { $accepted }
                default { $refused }
            }
            if ($case -in 'rename','uploadFailure') { Assert-ForeignItems $case $log }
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
    foreach ($name in 'New-InstallerFile','Get-AppFile','Remove-LocalAppFile','Get-DownloadedAppFile','Get-LocalAppFile','New-LocalUploadInfo') {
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
        if ((Split-Path $OutFile -Leaf) -in 'download.pkg','fixture.pkg',$colonName,'Eclipse-IDE-for-C-C++-Developers-4.42.dmg') { [IO.File]::WriteAllText($OutFile, 'original') }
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
        return $client
    }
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
    $copy = Get-AppFile 'FILE://./fixture.pkg' 'fixture.pkg' $sha $root
    $localDir = Split-Path $copy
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
            [IO.File]::WriteAllText("$copy.bin", 'encrypted')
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
        try { $copy = Get-AppFile $url 'fixture.pkg' $sha; Remove-LocalAppFile $copy }
        catch { $rejected = $true }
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
