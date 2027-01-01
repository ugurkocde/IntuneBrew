$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew.ps1') -Raw
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
$statements = $ast.EndBlock.Statements
$local = $statements | Where-Object { $_.Extent.Text.StartsWith('if ($LocalFile) {') }
$catalog = $statements | Where-Object {
    $_ -is [Management.Automation.Language.ForEachStatementAst] -and
    $_.Condition.Extent.Text -eq '$appsToUpload' -and $_.Body.Extent.Text.Contains('Get-AppFile')
}
if (!$local -or !$catalog) { throw 'Upload branches missing.' }
$helpers = $statements | Where-Object {
    $_.Name -in 'Request-RenewedSasUri','Wait-IntuneUpload','Test-UploadFailure','Remove-LocalAppFile','Add-IntuneAppLogo','Format-TimeSpanForSummary'
}
$encrypt = $statements | Where-Object Name -eq EncryptFile
$fixture = @'
param($step, $fault, $preference = 'Continue', $failurePoint, [switch]$LocalFile, [switch]$NonInteractive)
$ErrorActionPreference = $preference
$ErrorView = 'NormalView'
if ($NonInteractive) { $ErrorActionPreference = 'Stop' }
class GraphFailure : System.Net.Http.HttpRequestException {
    [System.Net.Http.HttpResponseMessage]$Response
    GraphFailure([int]$code) : base("HTTP $code refused") {
        $this.Response = [System.Net.Http.HttpResponseMessage]::new($code)
    }
}
class ApiFailure : System.Exception {
    [int]$ResponseStatusCode
    ApiFailure([int]$code) : base("HTTP $code refused") { $this.ResponseStatusCode = $code }
}
function Invoke-Fault {
    [CmdletBinding()]param($at)
    if ($at -ne $step) { return }
    Write-Host "Fault at $at"
    $exception = switch ($fault) {
        invalid {
            $errorResponse = [Exception]::new('Invalid status')
            $errorResponse | Add-Member NoteProperty ResponseStatusCode 'unknown'
            $errorResponse
        }
        499 { [ApiFailure]::new(499) }
        refused { [AggregateException]::new('All refused', [Exception[]]@([ApiFailure]::new(401), [ApiFailure]::new(409))) }
        nested { [AggregateException]::new('Nested refusals', [AggregateException]::new([ApiFailure]::new(403))) }
        statusOnly { [Net.Http.HttpRequestException]::new('Status only', $null, [Net.HttpStatusCode]::Forbidden) }
        emptyAggregate { [AggregateException]::new('No attempts') }
        mixed { [AggregateException]::new('Unclear result', [Exception[]]@([TimeoutException]::new(), [ApiFailure]::new(403))) }
        aggregate { [AggregateException]::new('Retries exhausted', [Exception[]]@([ApiFailure]::new(504), [ApiFailure]::new(503))) }
        lost { [Net.Http.HttpRequestException]::new('Connection lost') }
        timeout { [TimeoutException]::new('Request timed out') }
        locked { [IO.IOException]::new('Installer locked') }
        missing { [IO.FileNotFoundException]::new('Installer missing') }
        encryption { [Security.Cryptography.CryptographicException]::new('Encryption failed') }
        empty { [IO.IOException]::new('Empty reply') }
        default { [GraphFailure]::new([int]$fault) }
    }
    $record = [Management.Automation.ErrorRecord]::new($exception, 'InvokeGraphHttpResponseException', 'InvalidOperation', $null)
    if ($fault -match '^\d+$') { $record.ErrorDetails = [Management.Automation.ErrorDetails]::new("HTTP/2.0 $fault refused") }
    $PSCmdlet.ThrowTerminatingError($record)
}
$id = '11111111-1111-1111-1111-111111111111'
$installer = "$PSScriptRoot/fixture.pkg"
$logoPath = "$PSScriptRoot/logo.png"
$installScripts = @{}
$updateSummaries = $uploadFailures = @()
$appsToUpload = @(@{Name='Fixture'; FormattedName='Fixture'; IntuneVersion='Not in Intune'
    Manifest=@{name='Fixture'; version='2.0'; bundleId='test.fixture'; fileName='fixture.pkg'} })
function Get-AppFile {
    $dir = Join-Path $PSScriptRoot 'download'
    $null = [IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir 'fixture.pkg'
    [IO.File]::Copy($installer, $path)
    $script:LocalInstallerDirectories = @{ $path = @{ $path = $true } }
    $path
}
function Show-FilePickerDialog { param($Title,$Filter) if ($Title -match 'PNG') { "$PSScriptRoot/logo.png" } else { $installer } }
function Read-Host {
    param($Prompt)
    if ($Prompt -eq 'Version') { '2.0' } elseif ($Prompt) { 'Fixture' } elseif ($step -eq 'logo' -or $failurePoint -like 'write:*logo*') { 'y' } else { 'n' }
}
function Get-FormattedAppName { 'Fixture' }
function Set-IntuneVersionDetection {}
function Start-Sleep {}
function Disconnect-MgGraph {
    Write-Information "Sign-out attempted ($ErrorActionPreference)" -InformationAction Continue
    if ($step -eq 'disconnect' -or $failurePoint -in 'Could not disconnect','signOut') { throw 'Sign-out refused' }
}
# A failed host write terminates the statement. A plain throw would terminate the script.
if ($failurePoint -like 'write:*') {
    function Write-Host {
        [CmdletBinding()]param([Parameter(Position=0)]$Object,$ForegroundColor,[switch]$NoNewline)
        if ("$Object".Contains($failurePoint.Substring(6))) {
            $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
                [IO.IOException]::new('No space left on device'), 'HostWrite', 'WriteError', $null))
        }
        Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
    }
}
elseif ($failurePoint) {
    function Write-Host {
        param($Object,$ForegroundColor,[switch]$NoNewline)
        if (("$Object" -match "^$failurePoint") -or
            ($failurePoint -eq 'bothStreams' -and "$Object" -like 'Check the unfinished*')) { throw "Write failed at $failurePoint" }
        Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
    }
}
if ($failurePoint -eq 'write:cleanupWarning') {
    function Write-Warning {
        [CmdletBinding()]param([Parameter(Position=0)]$Message)
        $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new(
            [IO.IOException]::new('No space left on device'), 'WarningWrite', 'WriteError', $null))
    }
}
if ($failurePoint -eq 'continuedFault') {
    function Write-Error {
        [CmdletBinding()]param($ErrorRecord)
        Write-Information "Original error attempted: $ErrorRecord" -InformationAction Continue
        throw 'Error output failed'
    }
}
if ($failurePoint -eq 'bothStreams') {
    function Write-Error {
        [CmdletBinding()]param($Message)
        Write-Information 'Fallback attempted' -InformationAction Continue
        throw 'Error output failed'
    }
}
if ($step -in 'stagePath','filePath') {
    function Join-Path {
        [CmdletBinding()]param($Path,$ChildPath)
        if (($step -eq 'stagePath' -and $ChildPath -like 'IntuneBrew-*') -or
            ($step -eq 'filePath' -and $ChildPath -eq 'installer.bin')) { Write-Error 'Cannot build path' }
        Microsoft.PowerShell.Management\Join-Path @PSBoundParameters
    }
}
function Invoke-WebRequest { throw 'Unexpected web request' }
function Invoke-RestMethod { throw 'Unexpected REST request' }
function Get-Item {
    [CmdletBinding()]param($LiteralPath)
    if (($step -eq 'sourceSize' -and $LiteralPath -eq $installer) -or
        ($step -eq 'encryptedSize' -and $LiteralPath -eq $encryptedFilePath)) { Write-Error 'Cannot read file size' }
    Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath
}
function New-Item {
    [CmdletBinding()]param($ItemType, $Path)
    if ($step -eq 'stage') { Write-Error 'Cannot create staging directory' }
    [IO.File]::WriteAllText("$PSScriptRoot/stage.txt", $Path)
    [IO.Directory]::CreateDirectory($Path)
}
function EncryptFile($sourceFile,$installerCopy,$targetFile,$ownedFiles) {
    Write-Host 'Step read'
    Invoke-Fault read
    if ($step -eq 'missingFile') { $sourceFile = "$PSScriptRoot/gone.pkg" }
    if ($step -eq 'lockFile') { $lock = [IO.File]::Open($sourceFile, 'Open', 'Read', 'None') }
    try {
        Write-Host 'Step encrypt'
        $result = Invoke-Encryption $sourceFile $installerCopy $targetFile $ownedFiles
        Invoke-Fault encrypt
        $result
    } finally { if ($lock) { $lock.Dispose() } }
}
function UploadFileToAzureStorage {
    Write-Host 'Step upload'
    Invoke-Fault upload
    if ($step -eq 'renew') {
        $script:renewing = $true
        if ((Request-RenewedSasUri $fileStatusUri) -ne 'renewed') { throw 'Renewal failed' }
    }
}
function Invoke-MgGraphRequest {
    [CmdletBinding()]param($Method, $Uri, $Body)
    if ($script:renewing) {
        if ($Method -eq 'POST') { return }
        if (++$script:reads -eq 1) { Write-Error 'Transient renewal error'; return }
        $script:renewing = $false
        return @{azureStorageUri='renewed'}
    }
    $at = switch -Regex ($Uri) {
        '/mobileApps$' { 'create' }
        '/contentVersions$' { 'version' }
        '/files$' { 'register' }
        '/commit$' { 'commit' }
        '/files/[^/]+$' { if ($script:committed) { 'status' } else { 'address' } }
        "/$id$" {
            if ($Method -eq 'DELETE') { 'delete' }
            elseif ($Method -eq 'GET') { 'publication' }
            elseif ($Body -match 'largeIcon') { 'logo' }
            else { 'patch' }
        }
    }
    Write-Host "Request $at"
    if ($at -eq 'register' -and $step -eq 'disconnect') { throw 'Registration refused' }
    if ($at -eq $step -and $fault -ne 'ok') {
        if ($fault -ne 'empty') { Invoke-Fault $at }
        elseif ($at -notin 'commit','patch') { return }
    }
    switch ($at) {
        create { @{id=$id} }
        version { @{id='5'} }
        register { @{id='file'} }
        address { @{uploadState='azureStorageUriRequestSuccess'; azureStorageUri='https://storage.invalid/?sig=dummySignature'} }
        commit { $script:committed = $true }
        status { @{uploadState='commitFileSuccess'} }
        publication { @{publishingState='published'; committedContentVersion='5'} }
    }
}
'@

$dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
$originals = @{'fixture.pkg'='installer'; 'fixture.pkg.bin'='sibling'; 'logo.png'='logo'}
$causes = @{
    nested='Nested refusals'; statusOnly='Status only'; emptyAggregate='No attempts'
    invalid='Invalid status'; refused='All refused'; mixed='Unclear result'
    aggregate='HTTP 503 refused'; lost='Connection lost'; timeout='Request timed out'
    locked='Installer locked'; missing='Installer missing'; encryption='Encryption failed'; empty='Empty reply'
}
$steps = 'version','read','encrypt','register','address','upload','commit','status','patch','publication'
$cases = foreach ($at in $steps) {
    foreach ($fault in '400','403','404','429','500','503','504','aggregate','lost','timeout','empty','locked','missing','encryption') {
        "$at/$fault"
    }
}
$cases += 'none/ok','logo/ok','logo/403','lockFile/locked','missingFile/missing'
# Expected exits after app creation, in order (interactive Continue, -NonInteractive).
# Once publication is confirmed, preserve the measured behaviour of 31df12b2.
$exits = [ordered]@{
    'write/ok/Continue/write:Processing content version' = 1,1
    'version/403' = 1,1
    'write/ok/Continue/write:Content version created' = 1,1
    'write/ok/Continue/write:Encrypting application file' = 1,1
    'stagePath/403' = 1,1
    'filePath/403' = 1,1
    'stage/403' = 1,1
    'read/403' = 1,1
    'encrypt/403' = 1,1
    'write/ok/Continue/write:Encryption complete' = 1,1
    'write/ok/Continue/write:Uploading to Azure Storage' = 1,1
    'sourceSize/403' = 1,1
    'encryptedSize/403' = 1,1
    'register/403' = 1,1
    'address/403' = 1,1
    'upload/403' = 1,1
    'write/ok/Continue/write:Upload completed successfully' = 1,1
    'write/ok/Continue/write:Committing file' = 1,1
    'commit/403' = 1,1
    'status/403' = 1,1
    'patch/403' = 1,1
    'publication/403' = 1,1
    # Published
    'published/ok/Continue/write:Adding app logo' = 0,1
    'published/ok/Continue/write:Using local logo file' = 0,0
    'logo/403' = 0,0
    'published/ok/Continue/write:Logo added successfully' = 0,0
    'published/ok/Continue/cleanupWarning' = 0,0
    'published/ok/Continue/write:cleanupWarning' = 0,1
    'published/ok/Continue/write:Successfully uploaded' = 0,1
    'published/ok/Continue/write:Intune Portal URL' = 0,1
    'published/ok/Continue/write:Operation completed successfully' = 0,1
    'published/ok/Continue/signOut' = 1,1
    'published/ok/Continue/write:Disconnected from Microsoft Graph' = 0,1
}
$pwsh = (Get-Process -Id $PID).Path
try {
    foreach ($key in $originals.Keys) { [IO.File]::WriteAllText("$dir/$key", $originals[$key]) }
    Set-Content "$dir/child.ps1" @(
        $fixture
        ($helpers.Extent.Text -replace 'function Remove-LocalAppFile ', 'function Invoke-Cleanup ')
        'function Remove-LocalAppFile { param($Path,$Files,$FileOnly)
            Invoke-Cleanup @PSBoundParameters
            if ($failurePoint -in "cleanupWarning","write:cleanupWarning") { Write-Warning "Could not remove temporary file" }
            if ($failurePoint -eq "cleanupFault") { throw "Cleanup failed" }
        }'
        $encrypt.Extent.Text.Replace('function EncryptFile(', 'function Invoke-Encryption(')
        $local.Extent.Text
        'if ($LocalFile) { exit 99 }'
        $source.Substring($catalog.Extent.StartOffset)
    )
    # Simulate the host continuing past a suppressed rethrow in either mode.
    $child = Get-Content "$dir/child.ps1" -Raw
    $upload = $local.Find({ param($node)
        $node -is [Management.Automation.Language.TryStatementAst] -and $node.CatchClauses.Count -and
        $node.Body.Extent.Text.Contains('$published = $true')
    }, $true)
    if ($upload) {
        $rethrow = $upload.CatchClauses[0].Body.Statements[-1]
        if ($rethrow.Extent.Text -ne 'throw') { throw 'Missing upload rethrow' }
        $offset = $child.IndexOf($local.Extent.Text) + $rethrow.Extent.StartOffset - $local.Extent.StartOffset
        Set-Content "$dir/continued.ps1" $child.Remove($offset, $rethrow.Extent.Text.Length)
    }
    foreach ($localMode in $true,$false) {
        $rows = $cases
        if ($localMode) {
            $rows += @($exits.Keys | Where-Object { $_ -notin $cases })
            $rows += 'commit/401','commit/408','commit/409','commit/499','commit/invalid','commit/refused',
                'commit/mixed','commit/nested','commit/statusOnly','commit/emptyAggregate','disconnect/403'
        }
        # Exercise the native process exit and error rendering at each local step.
        $processCases = if ($localMode) { @($steps | ForEach-Object { "$_/403" }) + 'none/ok' }
                        else { 'register/403','patch/403','none/ok' }
        foreach ($silent in $false,$true) {
            $options = @()
            if ($localMode) { $options += '-LocalFile' }
            if ($silent) { $options += '-NonInteractive' }
            $checks = @($rows)
            if ($localMode) {
                foreach ($pref in 'SilentlyContinue','Ignore','Stop','Inquire') {
                    foreach ($item in 'register/403','commit/403','publication/403','none/ok') { $checks += "$item/$pref" }
                }
                foreach ($point in 'Check the unfinished','Another attempt','Intune may still publish','Disconnected from','Could not disconnect','cleanupFault','bothStreams') {
                    $checks += "commit/timeout/Continue/$point"
                }
                $checks += 'register/403/Ignore/continued','register/403/Ignore/continuedFault'
                if (!$silent) { $checks += 'renew/ok' }
            }
            foreach ($row in $checks) {
                $at,$fault,$pref,$point = $row.Split('/')
                $case = "$at/$fault"
                if ($point -eq 'continued' -or (!$pref -and $case -in $processCases) -or ($row -eq 'register/403/SilentlyContinue' -and !$silent)) {
                    if (!$pref) { $pref = 'Continue' }
                    $scriptName = if ($point -eq 'continued') { 'continued.ps1' } else { 'child.ps1' }
                    $log = & $pwsh -NoProfile -File "$dir/$scriptName" $at $fault $pref @options 2>&1 | Out-String -Width 4096
                    $code = $LASTEXITCODE
                } else {
                    # A fresh runspace keeps preferences, errors and script state isolated.
                    $ps = [powershell]::Create()
                    try {
                        $scriptName = if ($point -eq 'continuedFault') { 'continued.ps1' } else { 'child.ps1' }
                        $null = $ps.AddCommand("$dir/$scriptName").AddArgument($at).AddArgument($fault)
                        if ($pref) { $null = $ps.AddParameter('preference',$pref).AddParameter('failurePoint',$point) }
                        foreach ($option in $options) { $null = $ps.AddParameter($option.Substring(1)) }
                        $output = $failure = $null
                        try { $output = $ps.Invoke() }
                        catch { $failure = $_.Exception.Message }
                        $code = if ($failure) { 1 } else { [int]$ps.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE') }
                        $log = @($ps.Streams.Information; $ps.Streams.Warning; $ps.Streams.Error; $failure; $output) -join "`n"
                    } finally { $ps.Dispose() }
                }
                $label = "$row local=$localMode noninteractive=$silent exit=$code"
                if ($log -match 'dummySignature') { throw "Signature exposed in $label" }
                foreach ($key in $originals.Keys) {
                    if ([IO.File]::ReadAllText("$dir/$key") -cne $originals[$key]) { throw "$label changed $key" }
                }
                if (Test-Path "$dir/stage.txt") {
                    if (Test-Path -LiteralPath ([IO.File]::ReadAllText("$dir/stage.txt"))) { throw "$label left staging files" }
                    Remove-Item "$dir/stage.txt"
                }
                if (Test-Path "$dir/download") { throw "$label left catalog files" }
                $expected = if ($localMode -and $exits.Contains($row)) { $exits[$row] }
                if ($expected -and $code -ne $expected[[int]$silent]) { throw "Wrong exit $label $log" }
                if ($expected -and $at -in 'published','logo') {
                    $cause = if ($at -eq 'logo') { 'Could not add app logo' }
                        elseif ($point -eq 'signOut') { 'Sign-out refused' }
                        elseif ($point -eq 'cleanupWarning') { 'Could not remove temporary file' }
                        else { 'No space left on device' }
                    $requests = [regex]::Matches($log, '(?m)^Request (\w+)') | ForEach-Object { $_.Groups[1].Value }
                    $order = 'create version register address commit status patch publication'
                    if ($at -eq 'logo' -or $point -eq 'write:Logo added successfully') { $order += ' logo' }
                    if ($log -notmatch $cause -or ($requests -join ' ') -ne $order -or
                        $log -match 'unfinished app|second entry|may still publish') { throw "Late error changed $label $log" }
                    $closing = 'Successfully uploaded','Intune Portal URL','Operation completed successfully','Sign-out attempted','Disconnected from Microsoft Graph'
                    $reached = $code -eq 0 -or $point -eq 'signOut' -or ($point -replace '^write:') -in $closing
                    foreach ($line in $closing) {
                        $failed = $point -eq "write:$line"
                        if (($log -match $line) -ne ($reached -and !$failed)) { throw "Unexpected $line in $label $log" }
                        if (($failed -and $code -eq 1) -or ($point -eq 'signOut' -and $line -eq 'Sign-out attempted')) { $reached = $false }
                    }
                    continue
                }
                if ($at -eq 'renew' -and $log -notmatch 'Transient renewal error') { throw "Missed renewal $label" }
                $late = $at -in 'commit','status','patch','publication'
                $success = $at -in 'none','logo','renew' -or ($fault -eq 'empty' -and $at -in 'commit','patch')
                $delete = !$localMode -and !$success -and !$late
                if (($log -match 'Request delete') -ne $delete) { throw "Unexpected cleanup $label $log" }
                if ($success) {
                    $message = if ($localMode) { 'Successfully uploaded Fixture' } else { 'Successfully processed Fixture' }
                    if ($code -ne 0 -or $log -notmatch $message -or $log -notmatch 'Request publication' -or
                        $log -notmatch 'Disconnected from Microsoft Graph' -or $log -match 'unfinished app' -or
                        ($at -eq 'logo' -and $fault -eq 'ok' -and $log -notmatch 'Logo added successfully') -or
                        ($at -eq 'logo' -and $fault -eq '403' -and $log -notmatch 'Could not add app logo') -or
                        ($localMode -and $at -eq 'none' -and $log -match 'Request logo')) { throw "Unexpected success $label $log" }
                    continue
                }
                if ($at -in $steps) {
                    $trace = [regex]::Matches($log, '(?m)^(?:Request|Step) (?!delete)(\w+)')
                    if ($trace[-1].Groups[1].Value -ne $at) { throw "Upload continued after $label $log" }
                }
                $cause = if ($point -like 'write:*') { 'No space left on device' }
                    elseif ($at -eq 'publication' -and $fault -ne 'empty') { 'read-back unavailable' }
                    elseif ($at -in 'sourceSize','encryptedSize') { 'Cannot read file size' }
                    elseif ($at -in 'stagePath','filePath') { 'Cannot build path' }
                    elseif ($at -eq 'stage') { 'Cannot create staging directory' }
                    elseif ($at -eq 'disconnect') { 'Registration refused' }
                    elseif ($at -in 'lockFile','missingFile') { 'OpenRead' }
                    elseif ($fault -eq 'empty' -and $at -eq 'version') { 'contentVersion ID|Content version creation returned no ID' }
                    elseif ($fault -eq 'empty' -and $at -eq 'register') { 'contentFile ID|Content file creation returned no ID' }
                    elseif ($fault -eq 'empty' -and $at -in 'address','status','publication') { 'unresolved at' }
                    elseif ($causes[$fault]) { $causes[$fault] }
                    else { "HTTP/2.0 $fault refused" }
                if ($code -ne 1 -or $log -notmatch $cause -or $log -match 'Successfully uploaded|Successfully processed|operations? completed successfully') {
                    throw "Expected $cause in $label $log"
                }
                if ($localMode) {
                    if ($point -eq 'continuedFault' -and ($failure -or $log -notmatch 'Original error attempted')) {
                        throw "Failed error output changed exit path $label $log"
                    }
                    if ($point -eq 'bothStreams' -and $log -notmatch 'Fallback attempted') { throw "Missed fallback $label" }
                    $refused = $at -eq 'commit' -and $fault -in '400','401','403','404','409','499','refused','nested','statusOnly'
                    $disconnectFailed = $at -eq 'disconnect' -or $point -eq 'Could not disconnect'
                    if (($log -match "Check the unfinished app 'Fixture' \(version 2.0, ID: 11111111-1111-1111-1111-111111111111\) in Intune") -ne ($point -ne 'bothStreams') -or
                        $log -notmatch 'Another attempt creates a second entry' -or
                        ($log -match 'may still publish') -ne ($late -and !$refused) -or
                        $log -notmatch 'Sign-out attempted \(Stop\)' -or
                        ($log -match 'Disconnected from Microsoft Graph') -ne (!$disconnectFailed) -or
                        ($log -match 'Could not disconnect from Microsoft Graph') -ne $disconnectFailed) { throw "Missing guidance $label $log" }
                } elseif ($log -notmatch 'Upload failed for Fixture' -or $log -match 'Check the unfinished app') { throw "Catalog changed $label $log" }
            }
        }
    }
    Write-Host 'Local file and catalog upload failures passed.'
} finally { Remove-Item $dir -Recurse -Force }
