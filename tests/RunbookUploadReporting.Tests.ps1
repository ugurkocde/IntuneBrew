$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew_Runbook.ps1') -Raw
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
$logger = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-Log' }, $true)
. ([scriptblock]::Create($logger.Extent.Text))
$wait = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Test-UploadFailure','Wait-IntuneUpload','Invoke-AssignmentRead','Write-AssignmentMoveWarning' }, $true)
foreach ($definition in $wait) { . ([scriptblock]::Create($definition.Extent.Text)) }
$start = $source.IndexOf('# Main script for uploading only newer apps')
$production = [scriptblock]::Create($source.Substring($start))

function Clear-MemoryAggressively {}
function Is-ValidUrl { $true }
function Disconnect-MgGraph {}
function Add-IntuneAppLogo {}
function Start-Sleep {}
function UploadFileToAzureStorage {}
function Get-PSDrive {
    if ($case -eq 'space' -and $app.Name -eq 'Broken') { return @{ Free = 0 } }
    return @{ Free = 2GB }
}
function Invoke-WebRequest { @{ Headers = @{ 'Content-Length' = '10' } } }
function Download-AppFile {
    $path = Join-Path $PWD 'fixture.dmg'
    Set-Content $path 'fixture'
    return $path
}
function EncryptFile { Set-Content "$($args[0]).bin" 'encrypted'; return @{} }
function Get-IntuneAppAssignments { $script:reads += $app.Name; return @() }
function Invoke-MgGraphRequest {
    [CmdletBinding()]
    param($Method, $Uri, $Body)
    if ($Method -eq 'PATCH' -and $app.Name -eq 'Broken' -and $case -eq 'patch') {
        Write-Error 'PATCH refused'
        return
    }
    if ($Method -eq 'GET' -and $Uri -like '*/mobileApps/new') { return @{ publishingState='published'; committedContentVersion='new' } }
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
        if ($app.Name -eq 'Broken') { $script:commits++ }
        $script:committed = $true
        return
    }
    if ($Uri -like '*/mobileApps') { $script:committed = $false }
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
        @{ Name = $name; GitHubVersion = '2'; IntuneAppId = $name; JsonUrl = 'fixture'
            Manifest = @{ name = $name; version = '2'; fileName = 'fixture.dmg'; url = 'fixture' } }
    })
    $failedCases = @()
    foreach ($case in 'patch','storage','commit','timeout','space','warning') {
        foreach ($withWarning in $false, $true) {
            if ($case -ne 'patch' -and $withWarning -ne ($case -eq 'warning')) { continue }
            $script:reads = @()
            $script:commits = 0
            $script:polls = @{ storage = 0; commit = 0 }
            $script:assignmentWarnings = @()
            if ($withWarning) { $script:assignmentWarnings += 'Other' }
            $output = & { $ErrorActionPreference = 'Continue'; & $production } *>&1 | Out-String
            $failed = $case -in 'patch','timeout','space','storage','commit'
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
    if ($failedCases.Count) { throw "Runbook regression: $($failedCases -join ', ')" }
}
finally { Pop-Location; Remove-Item -LiteralPath $root -Recurse -Force }
Write-Host 'Runbook upload failure reporting passed.'
