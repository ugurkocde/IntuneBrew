$ErrorActionPreference = 'Stop'

class UploadAttempt : Exception {
    [int]$ResponseStatusCode
    UploadAttempt([int]$code) : base("HTTP request failed with status code: $([Net.HttpStatusCode]$code)") {
        $this.ResponseStatusCode = $code
    }
}

function New-Failure($kind) {
    switch ($kind) {
        io { return [IO.IOException]::new('Connection lost') }
        nestedIO { return [AggregateException]::new('Read failed', [IO.EndOfStreamException]::new('Reply interrupted')) }
        { $_ -in 'ServiceUnavailable','BadGateway','Forbidden','unrecognized' } {
            $failure = [Exception]::new("Original cause ($kind)")
            $failure | Add-Member NoteProperty ResponseStatusCode $kind
            return $failure
        }
        reset { return [Net.Http.HttpRequestException]::new('Connection reset') }
        timeout { return [Threading.Tasks.TaskCanceledException]::new('Request timed out') }
        legacy { return [InvalidOperationException]::new('Too many retries performed') }
        unknown { return [Exception]::new('Invalid request') }
    }
    if ($kind -match '^(429|503|504)$|,') {
        $codes = if ($kind -match ',') { $kind -split ',' } else { @($kind) * 4 }
        $attempts = foreach ($code in $codes) {
            if ($code -eq 'reset') { New-Failure reset }
            else { [UploadAttempt]::new([int]$code) }
        }
        $series = [AggregateException]::new('Too many retries performed', [Exception[]]$attempts)
        if ($kind -match ',') { return [AggregateException]::new('Nested retries', $series) }
        return $series
    }
    $errorResponse = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$kind)
    $failure = [Net.Http.HttpRequestException]::new("HTTP/2.0 $kind $($errorResponse.ReasonPhrase)")
    $failure | Add-Member NoteProperty Response $errorResponse
    return $failure
}

function Start-Sleep { param($Seconds) $script:pauses += $Seconds }
function Invoke-MgGraphRequest {
    [CmdletBinding()]param($Method, $Uri, $Body)
    if ($Method -ne 'GET') { throw "Unexpected $Method" }
    $script:reads++
    if ($script:reads -eq $expireAt) { $script:clock.Elapsed = [TimeSpan]::FromSeconds($deadline) }
    $reply = $sequence[$script:reads - 1]
    if ($reply -eq 'empty') { return }
    if ($reply -eq 'pending') { return @{ uploadState = 'commitFilePending' } }
    if ($reply) { throw (New-Failure $reply) }
    if ($stage -eq 'Storage') { return @{ uploadState='azureStorageUriRequestSuccess'; azureStorageUri='fixture' } }
    return @{ uploadState='commitFileSuccess' }
}

function Check-Reads([string[]]$sequence, $expected, $cause = '', $expireAt = 0) {
    $script:reads = $script:pauses = 0
    $script:clock = @{ Elapsed = [TimeSpan]::Zero }
    $message = ''
    try { $null = Wait-IntuneUpload fixture $stage }
    catch { $message = [string]$_ }
    if ($script:reads -ne $expected -or $script:pauses -ne $interval * $expected -or
        ($cause -and !$message.Contains($cause)) -or (!$cause -and $message)) {
        throw "$file $stage [$sequence] expected $expected reads and '$cause', got $script:reads and '$message'"
    }
}

$temporary = '408','429','500','502','503','504','reset','timeout','legacy','503,429','io','nestedIO','ServiceUnavailable','BadGateway'
$permanent = '400','401','403','404','unknown','Forbidden','unrecognized'
foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
    $source = Get-Content (Join-Path $PSScriptRoot "../$file") -Raw
    $ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
    foreach ($node in $ast.EndBlock.Statements | Where-Object { $_.Name -in 'Test-UploadFailure','Wait-IntuneUpload' }) {
        . ([scriptblock]::Create($node.Extent.Text.Replace('[Diagnostics.Stopwatch]::StartNew()', '$script:clock')))
    }
    foreach ($invalid in $true, @{}, 'BadGateway,NotFound', @('BadGateway','Forbidden')) {
        $failure = [Exception]::new('Invalid status')
        $failure | Add-Member NoteProperty StatusCode $invalid
        if ((Test-UploadFailure $failure) -or !(Test-UploadFailure $failure -Creation)) {
            throw "$file treated an unknown status as an HTTP code"
        }
    }
    foreach ($stage in 'Storage','Commit') {
        $interval, $deadline = if ($stage -eq 'Storage') { 5,60 } else { 10,900 }
        foreach ($kind in $temporary) {
            Check-Reads @($kind) 2
            Check-Reads (@($kind) * 3) 4
            Check-Reads (@($kind) * 4) 4 (New-Failure $kind).Message
        }
        foreach ($kind in $permanent) { Check-Reads @($kind) 1 (New-Failure $kind).Message }
        Check-Reads @('500','reset','503','pending','504','timeout','502') 8
        Check-Reads @('500','reset','503','timeout') 4 'Request timed out'
        Check-Reads @('empty','empty','empty','empty') 5
        Check-Reads @('500','reset') 2 'Connection reset' 2
        $limit = $deadline / $interval
        Check-Reads (@('reset') + (@('pending') * ($limit - 1))) $limit 'Connection reset'
        Check-Reads ((@('pending') * ($limit - 1)) + '502') $limit '502'
    }
}
Write-Host 'Storage and commit status reads passed.'

# Exercise the production upload and its outer error handler with a signed dummy address.
function EncryptFile { @{} }
function Remove-AppFile {}
function Clear-MemoryAggressively {}
function Set-IntuneVersionDetection {}
function Write-Log { param($Message, $Type) Write-Host $Message }
function Invoke-Fault($request) {
    if ($request -ne $target) { return }
    $script:hits++
    if ($kind -eq 'empty') { return }
    throw (New-Failure $kind)
}
function Invoke-WebRequest {
    [CmdletBinding()]param($Method, $Uri, $Headers, $Body)
    if ($target -in 'renew','renewRead' -and !$script:renewing) { throw '403 Signed expiry time' }
    Invoke-Fault block
}
function Invoke-RestMethod { param($Method, $Uri, $Body) Invoke-Fault blockList }
function Invoke-MgGraphRequest {
    [CmdletBinding()]param($Method, $Uri, $Body)
    if ($Method -eq 'DELETE') { $script:deleted = $true; return }
    $request = switch -Regex ($Uri) {
        '/mobileApps$' { 'create' }
        '/contentVersions$' { 'version' }
        '/files$' { 'file' }
        '/renewUpload$' { $script:renewing = $true; 'renew' }
        '/commit$' { $script:committing = $true; 'commit' }
        '/files/[^/]+$' {
            if ($script:committing) { 'commitRead' }
            elseif ($script:renewing) { 'renewRead' }
            else { 'address' }
        }
        default { if ($Method -eq 'PATCH') { 'patch' } else { 'publication' } }
    }
    Invoke-Fault $request
    if ($request -eq $target) { return }
    if ($Uri -match 'contentVersions//|/files/$') { throw 'Missing dependent ID' }
    switch ($request) {
        create { @{ id=$id } }
        version { @{ id='2' } }
        file { @{ id='file' } }
        address { @{ uploadState='azureStorageUriRequestSuccess'; azureStorageUri=$signed } }
        renewRead { @{ azureStorageUri=$signed } }
        commitRead { @{ uploadState='commitFileSuccess' } }
        publication { @{ publishingState='published'; committedContentVersion='2' } }
    }
}

$messages = [ordered]@{
    create = 'Creating (new )?app in Intune'
    version = 'Processing content version'
    file = 'Uploading to Azure Storage'
    address = 'Uploading to Azure Storage'
    block = 'Failed to upload block'
    blockList = 'Failed to upload file|Failed all upload attempts'
    commit = 'Committing file'
    commitRead = 'Committing file'
    patch = 'Commit or finalization status is incomplete|Kept entry'
    publication = 'Publication unresolved'
    renew = 'Upload URL renewal request failed'
    renewRead = 'Uploading to Azure Storage'
}
$id = '11111111-1111-1111-1111-111111111111'
$signed = 'https://storage.invalid/file?sig=dummySignature'
$appDisplayName = 'Fixture'
$appVersion = $appBundleVersion = '2.0'
$app = @{ Name=$appDisplayName; GitHubVersion=$appVersion }
$appType = 'macOSPkgApp'
$safeToDelete = $true
$appFilePath = Join-Path ([IO.Path]::GetTempPath()) ("upload-" + [guid]::NewGuid() + '.pkg')
try {
    Set-Content -LiteralPath $appFilePath -Value 'test'
    Set-Content -LiteralPath "$appFilePath.bin" -Value 'test'
    foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
        $book = $file -like '*Runbook*'
        $source = Get-Content (Join-Path $PSScriptRoot "../$file") -Raw
        $ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
        $helpers = 'Test-UploadFailure','Wait-IntuneUpload','Request-RenewedSasUri','UploadFileToAzureStorage'
        foreach ($node in $ast.EndBlock.Statements | Where-Object { $_.Name -in $helpers }) {
            . ([scriptblock]::Create($node.Extent.Text.Replace('8 * 1024 * 1024','1024')))
        }
        $start = if ($book) { $source.LastIndexOf('if ($UseExistingIntuneApp -and $app.LatestAppId)') }
                 else { $source.LastIndexOf('Write-Host "`n🔄 Creating app in Intune') }
        $end = $source.IndexOf('Wait-IntuneUpload $updateAppUri Publication', $start)
        $end = $source.IndexOf("`n", $end)
        $handler = $ast.Find({ param($n)
            $n -is [Management.Automation.Language.CatchClauseAst] -and
                $n.Extent.Text -match 'Critical error processing \$\(\$app.Name\)|Upload failed for \$appDisplayName'
        }, $true)
        $upload = [scriptblock]::Create('foreach ($item in 1) { try {' + $source.Substring($start, $end-$start) +
            '} ' + $handler.Extent.Text + ' }')
        if (!$book) {
            $start = $source.IndexOf('$createAppUri = ')
            $end = $source.IndexOf('Write-Host "✅ App created successfully', $start)
            $localCreate = [scriptblock]::Create($source.Substring($start, $end-$start))
        }
        foreach ($target in $messages.Keys) {
            foreach ($kind in $temporary + $permanent + 'empty' + '504,503' + 'reset,429' + '429,503' + '403,403') {
                $script:hits = 0
                $script:committing = $script:renewing = $script:deleted = $false
                $log = & $upload *>&1 | Out-String -Width 4000
                $cause = if ($kind -eq 'empty') { '' } else { (New-Failure $kind).Message }
                $uncertain = $kind -in '408','500','502','504','timeout','reset','unknown','legacy','io','nestedIO','BadGateway','unrecognized','empty','504,503','reset,429'
                $warning = "An unfinished app 'Fixture' (version 2.0) may be in Intune. Check Intune before trying again."
                $expected = $messages[$target]
                # Publication hides read errors on BASE. Empty write replies have no error text.
                if ($target -eq 'publication') { $cause = 'read-back unavailable' }
                if ($kind -eq 'empty') {
                    if ($target -eq 'create') { $cause = 'App creation returned no app ID.' }
                    if ($target -in 'address','commitRead','publication') { $cause = 'unresolved at' }
                    if ($target -in 'block','blockList','commit','patch','renew','renewRead') { $expected = 'Uploading to Azure Storage' }
                }
                $failed = $kind -ne 'empty' -and $target -ne 'renew'
                if ($kind -eq 'empty') { $failed = $target -in 'create','version','file','address','commitRead','publication' }
                if (($log -match 'Upload failed for Fixture|Critical error processing Fixture') -ne $failed -or
                    !$script:hits -or $log -match 'dummySignature' -or $log -notmatch $expected -or !$log.Contains($cause) -or
                    ($target -ne 'create' -and !$log.Contains($id)) -or
                    ($target -in 'create','address','commitRead' -and !$log.Contains($appDisplayName)) -or
                    ($target -in 'address','commitRead' -and $script:deleted -ne ($target -eq 'address')) -or
                    $log.Contains($warning) -ne ($target -eq 'create' -and $uncertain)) {
                    throw "$file $target $kind expected '$expected' and '$cause': $log"
                }
                if (!$book -and $target -eq 'create') {
                    $message = ''
                    try { & $localCreate } catch { $message = [string]$_ }
                    if ($kind -eq 'empty') { $cause = 'Missing newApp ID.' }
                    if (!$message.Contains($cause) -or $message.Contains($warning) -ne $uncertain) {
                        throw "Local creation $kind lost cause or warning: $message"
                    }
                }
            }
        }
    }
}
finally { Remove-Item -LiteralPath $appFilePath, "$appFilePath.bin" -ErrorAction SilentlyContinue }
Write-Host 'Upload request messages passed.'
