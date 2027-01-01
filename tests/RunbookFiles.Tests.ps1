param([guid]$Child, [int]$Worker)
$ErrorActionPreference = 'Stop'

# Keep the process working directory as well as PowerShell's location out of the checkout.
if (!$Child -or $Child -eq [guid]::Empty) {
    $id = [guid]::NewGuid()
    $root = Join-Path ([IO.Path]::GetTempPath()) ('runbook-files-' + $id)
    $fixture = New-Item -ItemType Directory -Path $root
    Push-Location -LiteralPath $fixture.FullName
    $children = @()
    try {
        $shared = New-Item -ItemType Directory -Path (Join-Path $root 'concurrent')
        $exe = (Get-Process -Id $PID).Path
        $timer = [Diagnostics.Stopwatch]::StartNew()
        foreach ($index in 1,2) {
            $children += Start-Process -FilePath $exe -WorkingDirectory $fixture.FullName -NoNewWindow -PassThru -ArgumentList @(
                '-NoProfile', '-NonInteractive', '-File', ('"' + $PSCommandPath + '"'), '-Child', $id.ToString(), '-Worker', $index
            )
        }
        foreach ($process in $children) {
            if (!$process.WaitForExit([Math]::Max(0, [int](60000 - $timer.ElapsedMilliseconds)))) {
                throw 'Runbook file test exceeded 60 seconds'
            }
        }
        foreach ($process in $children) {
            if ($process.ExitCode -ne 0) { throw "Runbook file test failed (exit $($process.ExitCode))" }
        }
        if (Get-ChildItem -LiteralPath $shared.FullName -Force) { throw 'Concurrent jobs left files behind' }
        Write-Host 'Runbook file isolation passed.'
    }
    finally {
        foreach ($process in $children) {
            if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() }
        }
        if ($PWD.Path -cne $fixture.FullName) { throw 'Unexpected fixture location' }
        Pop-Location
        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
    }
    return
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('runbook-files-' + $Child)
Set-Location -LiteralPath $root
if ((Get-Item -LiteralPath $root).FullName -cne $PWD.Path) { throw 'Unexpected child location' }
$source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew_Runbook.ps1') -Raw -Encoding UTF8
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
foreach ($name in 'Test-UploadFailure','Wait-IntuneUpload','Write-Log','Download-AppFile','EncryptFile','Add-IntuneAppLogo') {
    $definition = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
    $body = $definition.Extent.Text
    if ($name -eq 'EncryptFile') {
        # Retain actual handles so Unix can detect the same leak as Windows.
        $fault = @'
        if ($case -eq 'disk' -and $app.Name -eq 'First') {
            $script:handles = @($sourceStream, $targetStream)
            $cryptoStream = New-Object PSObject
            $cryptoStream | Add-Member ScriptMethod Dispose { throw 'fixture flush failed' }
            $cryptoStream | Add-Member ScriptMethod Write { throw 'fixture disk full during write' }
            $cryptoStream.Write()
        }
'@
        $closeFault = @'
        if ($case -eq 'close') {
            $cryptoStream.Dispose()
            $cryptoStream = New-Object PSObject
            $cryptoStream | Add-Member ScriptMethod Dispose { throw 'fixture close failed' }
        }
'@
        $body = $body.Replace('$encryptionCompleted = $true', '$encryptionCompleted = $true' + [Environment]::NewLine + $closeFault)
        $marker = '$cryptoStream = [System.Security.Cryptography.CryptoStream]::new'
        $body = $body.Replace($marker, $fault + [Environment]::NewLine + $marker)
    }
    . ([scriptblock]::Create($body))
}
# Avoid full collections for each three-byte fixture.
$loop = $source.Substring($source.IndexOf('# Main script for uploading only newer apps'))
$production = [scriptblock]::Create($loop.Replace('[System.GC]::Collect()', '$script:collected = $true').Replace('[System.GC]::WaitForPendingFinalizers()', '$script:finalized = $script:collected'))

function Assert-Fixture([string]$Path) {
    $prefix = $script:caseDir + [IO.Path]::DirectorySeparatorChar
    if (!$script:caseDir -or !($PWD.Path + [IO.Path]::DirectorySeparatorChar).StartsWith($prefix) -or
        ![IO.Path]::GetFullPath($Path).StartsWith($prefix)) {
        # The Runbook catches cleanup exceptions. Stop the child instead.
        [Console]::Error.WriteLine("Unsafe fixture location: $PWD / $Path")
        exit 2
    }
}
function Remove-Item {
    [CmdletBinding()]
    param([Alias('LiteralPath')][string]$Path, [switch]$Force, [switch]$Recurse)
    Assert-Fixture $Path
    if ($script:firstDir -and $Path -eq (Join-Path $script:firstDir 'app.pkg.bin')) {
        $script:attempts++
        if (!$script:finalized) { $script:missedGC = $true }
        if ($case -eq 'locked' -or ($case -eq 'retry' -and !$script:released)) {
            throw 'fixture cleanup refused'
        }
    }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $Path -Force:$Force -Recurse:$Recurse
}
function Clear-MemoryAggressively {
    if ($app.Name -eq 'Second') { $script:released = $true }
}
function Is-ValidUrl { $true }
function Start-Sleep {}
function Get-PSDrive {
    if ($app.Name -eq 'Second') {
        if ($case -ne 'locked' -and !$script:foreign -and $script:firstDir -and (Test-Path -LiteralPath $script:firstDir)) { return @{ Free = 0 } }
        if ($case -eq 'disk' -and ($script:handles[0].CanRead -or $script:handles[1].CanWrite)) { return @{ Free = 0 } }
    }
    return @{ Free = 2GB }
}
function Disconnect-MgGraph {}
function Invoke-MgGraphRequest {
    param($Method, $Uri, $Body)
    if ($case -in 'create','terminating' -and $Uri -like '*/mobileApps') { throw 'fixture app creation refused' }
    if ($case -eq 'logo' -and $Body -match 'largeIcon') { throw 'fixture logo refused' }
    if ($Uri -like '*/mobileApps') { $script:committed = $false }
    if ($Uri -like '*/commit') { $script:committed = $true }
    if ($Method -eq 'GET' -and $Uri -like '*/mobileApps/fixture') { return @{ publishingState='published'; committedContentVersion='fixture' } }
    if ($Method -eq 'GET') {
        if ($script:committed) { return @{ uploadState = 'commitFileSuccess' } }
        return @{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'fixture' }
    }
    return @{ id = 'fixture' }
}
function UploadFileToAzureStorage {
    if ($script:foreign -and $app.Name -eq 'First') {
        # The installer name is free again after encryption.
        [IO.File]::WriteAllBytes((Join-Path $script:firstDir 'app.pkg'), $original)
    }
    if ($case -in 'upload','retry','locked','logging' -and $app.Name -eq 'First') {
        $script:collected = $script:finalized = $false
        throw 'fixture upload failed'
    }
}
function Invoke-WebRequest {
    param($Uri, $Method, $OutFile)
    if ($Method -eq 'Head') {
        if ($case -eq 'collision' -and $appDirectory) {
            $script:firstDir = $appDirectory
            [IO.File]::WriteAllBytes((Join-Path $appDirectory 'app.pkg'), $original)
        }
        # A second job can create these after the extension sweep, before the download.
        if ($case -eq 'late' -and !$script:seeded) {
            foreach ($leaf in 'app.pkg','app.pkg.bin') {
                [IO.File]::WriteAllBytes((Join-Path $script:caseDir $leaf), $original)
            }
            $script:seeded = $true
        }
        return @{ Headers = @{ 'Content-Length' = '3' } }
    }
    Assert-Fixture $OutFile
    if ($case -in 'device','provider') { $script:unexpectedDownload = $true }
    if ($app.Name -eq 'First') { $script:firstDir = [IO.Path]::GetDirectoryName($OutFile) }
    if ($case -eq 'concurrent' -and $Uri -eq 'fixture') {
        # Both processes must reach the same download before either can finish.
        $marker = Join-Path $root "worker$Worker"
        [IO.File]::WriteAllText("$marker.tmp", $OutFile)
        [IO.File]::Move("$marker.tmp", $marker)
        $peer = Join-Path $root "worker$(3 - $Worker)"
        while (![IO.File]::Exists($peer)) { [Threading.Thread]::Sleep(10) }
        if ([IO.File]::ReadAllText($peer) -eq $OutFile) { throw 'Concurrent jobs shared a download' }
    }
    if ($Uri -eq 'fixture' -and $app.Name -eq 'First') {
        if ($script:foreign) {
            [IO.File]::WriteAllBytes((Join-Path $script:firstDir 'other.pkg'), $original)
            $null = [IO.Directory]::CreateDirectory((Join-Path $script:firstDir 'other'))
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $script:firstDir 'link') -Target (Join-Path $script:caseDir 'backup.pkg')
        }
        if ($case -in 'binary','icon') {
            $leaf = if ($case -eq 'binary') { 'app.pkg.bin' } else { 'temp_logo.png' }
            [IO.File]::WriteAllBytes((Join-Path $script:firstDir $leaf), $original)
        }
    }
    # Only an empty file reserved by this app may already exist.
    if ([IO.File]::Exists($OutFile) -and (!$appFiles -or !$appFiles[$OutFile] -or [IO.FileInfo]::new($OutFile).Length)) {
        $script:overwritten += [IO.Path]::GetFileName($OutFile)
    }
    if ($case -eq 'download' -or ($case -eq 'partial' -and $Uri -ne 'fixture')) {
        [IO.File]::WriteAllBytes($OutFile, [byte[]]@(1))
        throw 'fixture download interrupted'
    }
    [IO.File]::WriteAllBytes($OutFile, [byte[]]@(97,98,99))
}

$original = [byte[]]@(0,255,42,128)
$hash = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad' # abc
$errorsByCase = @()
$scenarios = if ($Worker -eq 1) {
    'concurrent','success','checksum','download','upload','two','late','download-empty','upload-empty','terminating','disk','logging-Continue',
    'close','foreign','icon','mkdir'
} else {
    'concurrent','unsupported','logo','create','none','eclipse','traversal','backslash','retry','locked','upload-next','logging-Stop',
    'upload-foreign','collision','binary','provider','partial'
}
if ($Worker -eq 1 -and $IsWindows) { $scenarios += 'device' }
foreach ($scenario in $scenarios) {
    $case = ($scenario -split '-')[0]
    $dir = if ($case -eq 'concurrent') { Get-Item -LiteralPath (Join-Path $root $scenario) }
           else { New-Item -ItemType Directory -Path (Join-Path $root $scenario) }
    $script:caseDir = $dir.FullName
    Push-Location -LiteralPath $script:caseDir
    # The parent owns cleanup. An enclosing try would alter error handling under Continue.
    $script:unexpectedDownload = $false
    $script:foreign = $scenario -in 'foreign','upload-foreign'
    $script:overwritten = @()
    $script:seeded = $false
    $script:released = $script:missedGC = $false
    $script:attempts = 0
    $script:handles = @()
    $script:firstDir = $null
    $protected = 'backup.pkg','image.dmg','data.bin','temp_logo.png','app.pkg','app.pkg.bin'
    if ($scenario -like '*-empty' -or $case -eq 'concurrent') { $protected = @() }
    else {
        $null = New-Item -ItemType Directory -Path (Join-Path $script:caseDir 'user')
        $protected += 'user/keep.pkg'
    }
    foreach ($leaf in $protected) {
        if ($case -eq 'late' -and $leaf -like 'app.pkg*') { continue }
        [IO.File]::WriteAllBytes((Join-Path $script:caseDir $leaf), $original)
    }
    $appsToUpload = @(@{ Name = 'First'; GitHubVersion = '2'; JsonUrl = 'fixture'
        Manifest = @{ name = 'First'; version = '2'; fileName = 'app.pkg'; url = 'fixture'; sha = $hash } })
    if ($case -eq 'checksum') { $appsToUpload[0].Manifest.sha = '0' * 64 }
    if ($case -eq 'unsupported') { $appsToUpload[0].Manifest.fileName = 'app.zip' }
    if ($case -eq 'eclipse') { $appsToUpload[0].Manifest.fileName = 'Eclipse-IDE-for-C/C++-Developers-4.42.dmg' }
    if ($case -eq 'traversal') { $appsToUpload[0].Manifest.fileName = '../app.pkg' }
    if ($case -eq 'backslash') { $appsToUpload[0].Manifest.fileName = '..\app.pkg' }
    if ($case -eq 'device') { $appsToUpload[0].Manifest.fileName = 'com9.pkg' }
    if ($case -eq 'provider') { $appsToUpload[0].Manifest.fileName = 'file::app.pkg' }
    if ($case -eq 'none') { $appsToUpload = @() }
    if ($case -in 'two','retry','locked','disk','logging' -or $script:foreign -or $scenario -eq 'upload-next') {
        $appsToUpload += @{ Name = 'Second'; GitHubVersion = '2'; JsonUrl = 'fixture'
            Manifest = @{ name = 'Second'; version = '2'; fileName = 'second.dmg'; url = 'fixture'; sha = $hash } }
    }
    Assert-Fixture (Join-Path $script:caseDir 'app.pkg')
    $output = & {
        $ErrorActionPreference = 'Continue'
        if ($case -eq 'none') {
            function New-Item { $script:unexpectedFolder = $true; throw 'Unexpected folder creation' }
        }
        if ($case -eq 'mkdir') {
            function New-Item {
                [CmdletBinding()]
                param($ItemType, $Path)
                if ($PSBoundParameters['ErrorAction'] -ne 'Stop') { $script:unexpectedFolder = $true }
                Write-Error 'fixture folder refused'
            }
        }
        if ($case -eq 'logging') {
            $ErrorActionPreference = ($scenario -split '-')[1]
            function Write-Log {
                param($Message, $Type)
                if ($Message -like 'Critical error processing First:*') { [int]'fixture-logging-error' }
                if ($Type -ne "Verbose") { $Message }
            }
            # No enclosing try here: it would change Continue semantics.
            if ($ErrorActionPreference -eq 'Continue') { & $production; return }
        }
        if ($case -eq 'terminating') {
            # Escape the per-app catch to exercise cleanup on a terminating error.
            function Write-Log {
                param($Message, $Type)
                if ($Message -like 'Critical error processing First:*fixture app creation refused*') {
                    throw 'fixture terminating error'
                }
            }
        }
        try { & $production }
        catch {
            if ($case -notin 'terminating','logging') { throw }
            $_.Exception.Message
        }
    } *>&1 | Out-String -Width 4096
    $expected = switch ($case) {
        terminating { 'fixture terminating error' }
        checksum { 'Security validation failed' }
        download { 'fixture download interrupted' }
        upload { 'fixture upload failed' }
        retry { 'fixture upload failed' }
        locked { 'fixture cleanup refused' }
        device { 'filename must be a basename' }
        partial { 'fixture download interrupted' }
        provider { 'filename must be a basename' }
        mkdir { 'fixture folder refused' }
        close { 'fixture close failed' }
        collision { 'Failed uploads: First\.' }
        binary { 'Failed uploads: First\.' }
        disk { 'fixture disk full during write' }
        logging { 'fixture-logging-error' }
        unsupported { 'Unsupported file type' }
        create { 'fixture app creation refused' }
        logo { 'fixture logo refused' }
        none { 'All operations completed successfully' }
        eclipse { 'Eclipse-IDE-for-C-C\+\+-Developers-4\.42\.dmg' }
        traversal { 'filename must be a basename' }
        backslash { 'filename must be a basename' }
        default { 'Successfully processed First' }
    }
    if ($script:unexpectedDownload -or $script:unexpectedFolder -or $output -notmatch $expected -or ($appsToUpload.Count -eq 2 -and $scenario -ne 'logging-Stop' -and
            ($output -notmatch 'Successfully processed Second' -or ($case -notin 'two','foreign' -and $output -notmatch 'Failed uploads: First\.'))) -or
        ($case -in 'close','mkdir' -and $output -notmatch 'Failed uploads: First\.') -or
        ($scenario -eq 'logging-Stop' -and $output -match 'Successfully processed Second|Failed uploads:') -or
        ($case -eq 'retry' -and ($script:attempts -ne 2 -or $script:missedGC -or $output -match 'fixture cleanup refused')) -or
        ($case -eq 'locked' -and ($script:attempts -ne 3 -or [regex]::Matches($output, 'fixture cleanup refused').Count -ne 1 -or
            $output.IndexOf('fixture cleanup refused') -lt $output.IndexOf('Successfully processed Second'))) -or
        ($case -in 'logo','eclipse','concurrent','success','two','late','none','foreign','icon','partial' -and $output -notmatch 'All operations completed successfully') -or
        ($case -in 'success','two','late','concurrent' -and $output -notmatch 'Logo added successfully')) {
        $errorsByCase += "Unexpected $scenario execution (attempts=$script:attempts): $output"
    }
    if ($case -eq 'concurrent') { Pop-Location; continue } # Parent checks after both jobs exit.
    if ($case -eq 'locked' -and (Test-Path -LiteralPath $script:firstDir)) {
        # Release the simulated permanent lock only after inspecting the final warning.
        Assert-Fixture $script:firstDir
        Microsoft.PowerShell.Management\Remove-Item -LiteralPath $script:firstDir -Recurse -Force
        $parent = [IO.Path]::GetDirectoryName($script:firstDir)
        Assert-Fixture $parent
        [IO.Directory]::Delete($parent)
    }
    $retained = @()
    if ($script:foreign -or $case -in 'collision','binary','icon') {
        $relative = $script:firstDir.Substring($script:caseDir.Length + 1).Replace('\', '/')
        $retained += $relative.Split('/')[0], $relative
        if ($script:foreign) {
            $protected += "$relative/other.pkg", "$relative/app.pkg"
            $retained += "$relative/other", "$relative/link"
            $link = Get-Item -LiteralPath (Join-Path $script:firstDir 'link') -ErrorAction SilentlyContinue
            if ($link.LinkType -ne 'SymbolicLink' -or $link.Target -ne (Join-Path $script:caseDir 'backup.pkg') -or
                ![IO.Directory]::Exists((Join-Path $script:firstDir 'other'))) {
                $errorsByCase += "Lost link or directory in $scenario"
            }
        }
        elseif ($case -eq 'collision') { $protected += "$relative/app.pkg" }
        elseif ($case -eq 'binary') { $protected += "$relative/app.pkg.bin" }
        else { $protected += "$relative/temp_logo.png" }
        if ([regex]::Matches($output, 'Warning: Could not remove ').Count -ne 1 -or
            !$output.Contains("Warning: Could not remove $script:firstDir.")) {
            $errorsByCase += "Missing or duplicate cleanup warning in $scenario"
        }
    }
    $missing = @()
    $changed = @()
    foreach ($leaf in $protected) {
        $file = Join-Path $script:caseDir $leaf
        if (![IO.File]::Exists($file)) { $missing += $leaf }
        elseif ([Convert]::ToBase64String([IO.File]::ReadAllBytes($file)) -cne [Convert]::ToBase64String($original)) {
            $changed += $leaf
        }
    }
    $allowed = @($protected) + $retained
    if ($protected.Count) { $allowed += 'user' }
    $extra = @(Get-ChildItem -LiteralPath $script:caseDir -Recurse -Force | Where-Object {
        $_.FullName.Substring($script:caseDir.Length + 1).Replace('\', '/') -notin $allowed
    })
    if ($missing.Count -or $changed.Count -or $extra.Count -or $script:overwritten.Count) {
        $errorsByCase += "${scenario}: missing=[$missing] changed=[$changed] overwritten=[$script:overwritten] extra=[$($extra.Name)]"
    }
    if ($PWD.Path -cne $script:caseDir) { throw 'Unexpected case location' }
    Pop-Location
}
if ($errorsByCase.Count) {
    $errorsByCase | ForEach-Object { Write-Host $_ }
    throw 'Runbook file isolation failed'
}
