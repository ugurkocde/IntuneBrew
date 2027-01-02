$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew_Runbook.ps1') -Raw
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
$logger = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-Log' }, $true)
. ([scriptblock]::Create($logger.Extent.Text))
$wait = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Test-UploadFailure','Wait-IntuneUpload','Invoke-AssignmentRead' }, $true)
foreach ($definition in $wait) { . ([scriptblock]::Create($definition.Extent.Text)) }
$start = $source.IndexOf('# Main script for uploading only newer apps')
$production = [scriptblock]::Create($source.Substring($start))

function Clear-MemoryAggressively {}
function Is-ValidUrl { $true }
function Disconnect-MgGraph { $script:disconnected = $true }
function Add-IntuneAppLogo {}
function Start-Sleep {}
$transfer = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'UploadFileToAzureStorage' }, $true)
. ([scriptblock]::Create($transfer.Extent.Text))
function Invoke-RestMethod { $script:transfers++ }
function Get-PSDrive {
    if ($case -eq 'space' -and $app.Name -eq 'Broken') { return @{ Free = 0 } }
    return @{ Free = 2GB }
}
function Invoke-WebRequest { @{ Headers = @{ 'Content-Length' = '10' } } }
function Download-AppFile {
    $path = Join-Path $appDirectory 'fixture.dmg'
    New-AppDownload $path
    Set-Content -LiteralPath $path 'fixture'
    return $path
}
function EncryptFile {
    $path = "$($args[0]).bin"
    New-AppDownload $path
    Set-Content -LiteralPath $path 'encrypted'
    if ($case -eq 'encrypted' -and $app.Name -eq 'Broken') { [IO.File]::Delete($path) }
    return @{}
}
function Get-IntuneAppAssignments { $script:reads += $app.Name; return @() }
function Invoke-MgGraphRequest {
    [CmdletBinding()]
    param($Method, $Uri, $Body)
    if ($case -in 'original','encrypted' -and $app.Name -eq 'Broken') {
        $script:requests += "$Method $($Uri.Split('/')[-1])"
        if ($Uri -like '*/contentVersions' -and $case -eq 'original') { [IO.File]::Delete($appFilePath) }
    }
    if ($Method -eq 'PATCH' -and $app.Name -eq 'Broken' -and $case -eq 'patch') {
        Write-Error 'PATCH refused'
        return
    }
    if ($Method -eq 'GET' -and $Uri -match '/mobileApps/(new|Next|Broken)$') { return @{ publishingState='published'; committedContentVersion='new' } }
    if ($Method -eq 'GET') {
        if ($app.Name -eq 'Broken') {
            $stage = if ($script:committed) { 'commit' } else { 'storage' }
            $script:polls[$stage]++
            if ($case -eq $stage -and $script:polls[$stage] -eq 1) {
                Write-Error 'Transient polling error'
                return
            }
            if ($script:committed -and $case -eq 'timeout') {
                # Bound the fixture even if the production retry loop regresses.
                if ($script:polls.commit -gt 10) { throw 'Exceeded commit polling limit' }
                return @{ uploadState = 'commitFileTimedOut' }
            }
        }
        if ($script:committed) { return @{ uploadState = 'commitFileSuccess' } }
        return @{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'fake' }
    }
    if ($Uri -like '*/commit') {
        if ($app.Name -eq 'Broken') {
            $script:commits++
            if ($case -eq 'refused') { Write-Error 'Commit refused' }
        }
        $script:committed = $true
        return
    }
    if ($Uri -like '*/contentVersions') { $script:committed = $false }
    return @{ id = 'new' }
}

# The production loop deletes installer files in its working directory.
$root = Join-Path ([IO.Path]::GetTempPath()) ('runbook-upload-' + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
Push-Location $root
try {
    $copyAssignments = $true
    $sharedAssignmentSources = @{}
    $fetchedAssignments = @{ Broken = @(); Next = @() }
    $appsToUpload = @(foreach ($name in 'Broken', 'Next') {
        @{ Name = $name; GitHubVersion = '2'; IntuneAppId = $name; LatestAppId = $name; JsonUrl = 'fixture'
            Manifest = @{ name = $name; version = '2'; fileName = 'fixture.dmg'; url = 'fixture' } }
    })
    $message = 'Installer file transferred. Intune still has to process it.'
    $failedCases = @()
    foreach ($case in 'refused','patch','storage','commit','timeout','space','warning') {
        foreach ($withWarning in $false, $true) {
            if ($case -ne 'patch' -and $withWarning -ne ($case -eq 'warning')) { continue }
            $script:reads = @()
            $script:commits = $script:transfers = 0
            $script:polls = @{ storage = 0; commit = 0 }
            $script:assignmentWarnings = @()
            if ($withWarning) { $script:assignmentWarnings += 'Other' }
            $output = & { $ErrorActionPreference = 'Continue'; & $production } *>&1 | Out-String
            $failed = $case -in 'refused','patch','timeout','space','storage','commit'
            if ($case -eq 'refused') {
                $first = ($output -split 'Commit refused', 2)[0]
                if ($first -eq $output -or $script:commits -ne 1 -or $script:transfers -ne 2 -or
                    [regex]::Matches($first, [regex]::Escape($message)).Count -ne 1 -or
                    [regex]::Matches($output, [regex]::Escape($message)).Count -ne 2 -or
                    $first -match 'Upload completed|Successfully uploaded|Upload successful|Successfully processed') {
                    throw "Misleading Runbook transfer log: $output"
                }
            }
            $expectedReads = if ($failed) { 'Next' } else { 'Broken,Next' }
            if (($failed -ne ($output -match 'Failed uploads.*Broken')) -or
                ($failed -eq ($output -match 'Successfully processed Broken')) -or
                ((!$failed -and !$withWarning) -ne ($output -match 'All operations completed successfully')) -or
                $output -notmatch 'Successfully processed Next' -or ($script:reads -join ',') -ne $expectedReads -or
                ($withWarning -ne ($output -match 'assignment warnings for Other')) -or
                ($case -in 'storage','commit' -and $script:polls[$case] -ne 1) -or
                ($case -eq 'space' -and $output -notmatch 'Not enough space to process Broken') -or
                ($case -eq 'timeout' -and ($script:polls.commit -ne 1 -or $script:commits -ne 1 -or
                    $output -notmatch 'commitFileTimedOut'))) {
                $failedCases += "$case (assignment warning: $withWarning)"
            }
        }
    }
    # Both reads follow version creation. A failed read must never reach /files.
    $copyAssignments = $false
    foreach ($case in 'original','encrypted') {
        foreach ($UseExistingIntuneApp in $false,$true) {
            $expected = if ($UseExistingIntuneApp) { 'POST contentVersions' }
                        else { 'POST mobileApps,POST contentVersions,DELETE new' }
            foreach ($caller in 'Continue','Stop') {
                foreach ($preference in 'Continue','Stop') {
                    $script:requests = @()
                    $script:disconnected = $false
                    $script:assignmentWarnings = @()
                    $output = & {
                        $ErrorActionPreference = $caller
                        & { $ErrorActionPreference = $preference; & $production }
                    } 2>&1
                    $log = $output -join "`n"
                    if (($script:requests -join ',') -ne $expected -or !$script:disconnected -or
                        @($output | Where-Object { $_ -is [Management.Automation.ErrorRecord] }).Count -or
                        $log -notmatch 'Critical error processing Broken' -or
                        $log -match 'All operations completed successfully|Successfully processed Broken' -or
                        $log -notmatch '(?s)Successfully processed Next.*Failed uploads: Broken\.\s*[^\n]*Disconnecting from Microsoft Graph\s*$' -or
                        (Get-ChildItem -LiteralPath $root -Directory -Filter 'IntuneBrew-*')) {
                        throw "$case existing=$UseExistingIntuneApp caller=$caller script=$preference requests=$script:requests log=$log"
                    }
                }
            }
        }
    }

    # Run the real output pipeline outside the test runner's error handler.
    $reader = @'
param($path,$message)
function Invoke-WebRequest {}
function Invoke-RestMethod { $script:transfers++ }
$script:transfers = 0
& {
    UploadFileToAzureStorage 'fake' $path
    'Reached commit'
} | ForEach-Object {
    if ("$_".Contains($message)) { '{' | ConvertFrom-Json } else { $_ }
}
"Next command: $? transfers=$script:transfers"
'@
    $path = Join-Path $root 'reader.bin'
    Set-Content $path 'encrypted'
    $ps = [powershell]::Create()
    $null = $ps.AddScript($logger.Extent.Text).AddStatement().AddScript($transfer.Extent.Text).AddStatement()
    $log = $ps.AddScript($reader).AddArgument($path).AddArgument($message).Invoke()
    $readerErrors = @($ps.Streams.Error | Where-Object { $_.InvocationInfo.MyCommand.Name -eq 'ConvertFrom-Json' })
    $ps.Dispose()
    if ($readerErrors.Count -ne 1 -or $log -contains 'Reached commit' -or $log -notcontains 'Next command: False transfers=1') {
        throw "Unexpected Runbook reader failure: $log $readerErrors"
    }
    if ($failedCases.Count) { throw "Runbook regression: $($failedCases -join ', ')" }
}
finally { Pop-Location; Remove-Item -LiteralPath $root -Recurse -Force }
Write-Host 'Runbook upload failure reporting passed.'
