$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../IntuneBrew.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$statements = @($ast.EndBlock.Statements)
$loops = @($statements | Where-Object {
    $_ -is [System.Management.Automation.Language.ForEachStatementAst] -and
    $_.Condition.Extent.Text -eq '$appsToUpload' -and $_.Body.Extent.Text.Contains('Get-AppFile')
})
if ($loops.Count -ne 1) { throw 'Expected one production catalog upload loop.' }
$loop = $loops[0]
$initializers = foreach ($name in @('existingAssignments', 'updateSummaries', 'uploadFailures')) {
    $statements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $_.Left.VariablePath.UserPath -eq $name -and $_.Extent.StartOffset -lt $loop.Extent.StartOffset
    } | Select-Object -Last 1
}
$wait = $statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in 'Test-UploadFailure','Wait-IntuneUpload' }
$local = $statements | Where-Object { $_.Extent.Text.StartsWith('if ($LocalFile) {') }
$production = (@($wait) + @($local) + @($initializers) + @($statements | Where-Object { $_.Extent.StartOffset -ge $loop.Extent.StartOffset }) |
    ForEach-Object { $_.Extent.Text }) -join "`n"

# The renaming logic normally normalizes unknown extensions before this branch.
# Exercise the actual defensive else block directly, without copying its logic.
$typeCheck = $loop.Find({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] -and
    $n.ElseClause -and $n.ElseClause.Extent.Text.Contains('Unsupported installer type.') }, $true)
if (-not $typeCheck) { throw 'Unsupported installer guard missing.' }
$unsupportedFailed = $false
$NonInteractive = $false; $fileExtension = '.unsupported'
foreach ($fixture in @(1)) {
    try { & ([scriptblock]::Create($typeCheck.ElseClause.Extent.Text.Trim().TrimStart('{').TrimEnd('}'))) }
    catch { $unsupportedFailed = $true }
}
if (-not $unsupportedFailed) { throw 'Unsupported installers must fail in interactive mode.' }

$prefix = @'
param([string]$Scenario, [string]$FixtureDirectory, $Preference, [switch]$LocalFile, [switch]$NonInteractive)
$ErrorActionPreference = if ($Preference) { $Preference } elseif ($Scenario -like 'noninteractive*') { 'Stop' } else { 'Continue' }
$script:ExpectedPreference = [string]$ErrorActionPreference
$NonInteractive = $NonInteractive -or $Scenario -like 'noninteractive*'
$heldApps = if ($Scenario -in @('held', 'failure-held')) { @('Fake held app') } else { @() }
$copyAssignments = $false
if ($Scenario -eq 'discovery-failure') {
    $script:discoveryFailed = $true
    $script:unresolvedApps = @('Skipped app')
}
if ($Scenario -in 'mixed', 'held') { $script:assignmentWarnings = @('Fixture app') }
$updateExistingIntuneApp = $Scenario -in @('existing-content-error', 'final-existing-failed')
$ScopeTagIds = @()
$installScripts = @{}
$script:Calls = @(); $script:Finalized = @(); $script:LocalCleanup = @()
$script:FilesStarted = 0; $script:Committed = $false; $script:Sleeps = 0
$script:CommitPolls = 0; $script:UploadCalls = 0; $script:SleepSeconds = @()
$appsToUpload = @(foreach ($index in 1..$(if ($Scenario -eq 'noninteractive-second-failure') { 3 } elseif ($Scenario -like 'size-*' -or $Scenario -in @('mixed', 'missing-second-id', 'noninteractive')) { 2 } else { 1 })) {
    $name = "Fake app $index"
    [pscustomobject]@{ Name=$name; FormattedName=$name; IntuneVersion='Not in Intune';
        LatestAppId=$(if ($updateExistingIntuneApp) { 'fake-existing-app' } else { $null });
        IntuneAppId=$(if ($updateExistingIntuneApp) { 'fake-existing-app' } else { $null });
        Manifest=@{name=$name; version='1.0'; bundleId='com.example.fake'; fileName="fake-$index.dmg";
            url='https://example.invalid/fake.dmg'; sha=('f'*64); description='Fake';
            homepage='https://example.invalid'; localManifestDirectory=$FixtureDirectory} }
})
function Get-AppFile {
    param($url,$fileName,$expectedHash,$localManifestDirectory)
    $script:FilesStarted++; $script:ActiveName = "Fake app $script:FilesStarted"
    $path = Join-Path $FixtureDirectory $fileName
    [IO.File]::WriteAllText($path, 'fake installer')
    return $path
}
function Set-IntuneVersionDetection { param($Payload,$Options) }
function Invoke-MgGraphRequest {
    [CmdletBinding()] param($Method,$Uri,$Body)
    $script:Calls += [pscustomobject]@{Method=$Method; Uri=$Uri}
    if ($Uri -match 'mobileApps//|contentVersions//|files//') { throw 'Dependent request used an empty ID.' }
    if ($Method -eq 'DELETE') {
        if ($Scenario -eq 'final-cleanup-error') { Write-Error 'FAKE cleanup rejected' }
        return
    }
    if ($Uri -eq 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps') {
        if ($Scenario -in @('create-rejection','failure-held','noninteractive') -or
            ($Scenario -eq 'mixed' -and $script:FilesStarted -eq 1) -or
            ($Scenario -eq 'noninteractive-second-failure' -and $script:FilesStarted -eq 2)) { Write-Error 'FAKE creation rejected'; return }
        if ($Scenario -eq 'missing-app-id' -or ($Scenario -eq 'missing-second-id' -and $script:FilesStarted -eq 2)) { return @{} }
        $script:Committed = $false
        return @{id="fake-app-$script:FilesStarted"}
    }
    if ($Uri -match '/contentVersions$') {
        if ($Scenario -in @('content-error','existing-content-error')) { Write-Error 'FAKE content rejected'; return }
        if ($Scenario -eq 'missing-version-id') { return @{} }
        return @{id='fake-version'}
    }
    if ($Uri -match '/files$') {
        $sizes = $Body | ConvertFrom-Json
        if (!$sizes.size -or !$sizes.sizeEncrypted) { $script:ZeroSize = $true }
        if ($Scenario -eq 'missing-file-id') { return @{} }
        return @{id='fake-file'}
    }
    if ($Uri -match '/commit$') {
        if ($Scenario -eq 'commit-error') { Write-Error 'FAKE commit rejected'; return }
        $script:Committed = $true; return
    }
    if ($Method -eq 'GET' -and $Uri -match '/mobileApps/[^/]+$') {
        return @{ publishingState='published'; committedContentVersion='fake-version' }
    }
    if ($Method -eq 'GET') {
        if ($Scenario -eq 'poll-error' -or ($Scenario -eq 'post-commit-poll-error' -and $script:Committed)) { Write-Error 'FAKE poll rejected'; return }
        if ($script:Committed -and $Scenario -like 'final-*') {
            $script:CommitPolls++
            if ($script:CommitPolls -le 10) { return @{uploadState='commitFileFailed'; isCommitted=$false} }
            switch ($Scenario) {
                'final-read-error' { Write-Error 'FAKE reconciliation read rejected'; return }
                'final-success' { return @{uploadState='commitFileSuccess'; isCommitted=$true} }
                'final-success-no-flag' { return @{uploadState='commitFileSuccess'} }
                'final-success-false' { return @{uploadState='commitFileSuccess'; isCommitted=$false} }
                'final-pending-success' {
                    if ($script:CommitPolls -eq 11) { return @{uploadState='commitFilePending'; isCommitted=$false} }
                    return @{uploadState='commitFileSuccess'; isCommitted=$true}
                }
                'final-pending' { return @{uploadState='commitFilePending'; isCommitted=$false} }
                'final-timedout' { return @{uploadState='commitFileTimedOut'; isCommitted=$false} }
                'final-failed-committed' { return @{uploadState='commitFileFailed'; isCommitted=$true} }
                'final-missing' { return @{uploadState='commitFileFailed'} }
                'final-null' { return @{uploadState='commitFileFailed'; isCommitted=$null} }
                'final-string-false' { return @{uploadState='commitFileFailed'; isCommitted='false'} }
                'final-numeric-zero' { return @{uploadState='commitFileFailed'; isCommitted=0} }
                default { return @{uploadState='commitFileFailed'; isCommitted=$false} }
            }
        }
        return @{uploadState=$(if ($script:Committed -and $Scenario -eq 'commit-state-failure') { 'commitFileFailed' }
            elseif ($script:Committed) { 'commitFileSuccess' } else { 'azureStorageUriRequestSuccess' });
            azureStorageUri='https://example.invalid/fake-storage'}
    }
    if ($Method -eq 'PATCH') {
        if ($Scenario -eq 'patch-error') { Write-Error 'FAKE finalization rejected'; return }
        $script:Finalized += $script:ActiveName; return
    }
    throw 'Unexpected fake Graph request.'
}
function Show-FilePickerDialog { Get-AppFile -fileName 'fixture.dmg' }
function Read-Host { param($Prompt) if ($Prompt) { 'Fixture' } else { 'n' } }
function Get-FormattedAppName { 'Fixture' }
function EncryptFile {
    param($sourceFile, $copy, $destination = "$sourceFile.bin")
    [IO.File]::WriteAllText($destination, 'fake encrypted bytes')
    # Make the real Get-Item fail after encryption, only for the first app.
    if ($script:FilesStarted -eq 1) {
        if ($Scenario -eq 'size-original') { [IO.File]::Delete($sourceFile) }
        if ($Scenario -eq 'size-encrypted') { [IO.File]::Delete($destination) }
    }
    return @{fake='encryption'}
}
function UploadFileToAzureStorage { param($sasUri,$filepath); $script:UploadCalls++ }
function Start-Sleep { param($Seconds); $script:Sleeps++; $script:SleepSeconds += $Seconds; if ($script:Sleeps -gt 25 -and ($Scenario -ne 'final-pending' -or $script:Sleeps -gt 91)) { throw 'Fake poll bound exceeded.' } }
function Remove-LocalAppFile {
    param($Path)
    $script:LocalCleanup += $Path
    if ($LocalFile) { [IO.File]::Delete($Path); [IO.Directory]::Delete($stage) }
}
function Disconnect-MgGraph { $script:Disconnected = $true }
function Format-TimeSpanForSummary { param($TimeSpan); return '0 seconds' }
function Add-IntuneAppLogo {
    param($appId,$appName,$appType,$localLogoPath)
    if ($Scenario -eq 'optional-error') { throw 'FAKE optional logo error' }
}
try { & {
'@
$suffix = @'
} }
finally {
    @{Calls=@($script:Calls); Finalized=@($script:Finalized); LocalCleanup=@($script:LocalCleanup);
      ZeroSize=$script:ZeroSize; Preference=[string]$ErrorActionPreference; ExpectedPreference=$script:ExpectedPreference;
      FilesStarted=$script:FilesStarted; UploadCalls=$script:UploadCalls; SleepSeconds=@($script:SleepSeconds);
      Disconnected=($script:Disconnected -eq $true)} |
        ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $FixtureDirectory 'receipt.json')
}
'@
$root = Join-Path ([IO.Path]::GetTempPath()) ('intunebrew-reporting-' + [guid]::NewGuid())
[IO.Directory]::CreateDirectory($root) | Out-Null
try {
    $child = Join-Path $root 'scenario.ps1'
    Set-Content -LiteralPath $child -Value ($prefix + "`n" + $production + "`n" + $suffix)
    $executable = (Get-Process -Id $PID).Path
    # Invoke from an independent caller scope. The script preference may differ
    # from the session preference even when the caller uses -NonInteractive.
    foreach ($scenario in 'size-original','size-encrypted') {
        foreach ($session in 'Continue','Stop') {
            foreach ($preference in 'Continue','Stop') {
                foreach ($silent in $false,$true) {
                    $label = "$scenario-$session-$preference-$silent"
                    $directory = Join-Path $root $label
                    $null = [IO.Directory]::CreateDirectory($directory)
                    $ps = [powershell]::Create()
                    $null = $ps.AddScript('param($session) $global:ErrorActionPreference = $session').AddArgument($session).AddStatement()
                    $null = $ps.AddCommand($child).AddArgument($scenario).AddArgument($directory).AddArgument($preference).AddParameter('NonInteractive',$silent)
                    $null = $ps.Invoke()
                    $code = $ps.Runspace.SessionStateProxy.GetVariable('LASTEXITCODE')
                    $log = $ps.Streams.Information -join "`n"
                    $ps.Dispose()
                    $receipt = Get-Content "$directory/receipt.json" -Raw | ConvertFrom-Json
                    $deleted = @($receipt.Calls | Where-Object Method -eq DELETE)
                    $expected = if ($silent) { '' } else { 'Fake app 2' }
                    if ($code -ne 1 -or $log -notmatch 'Upload failed for Fake app 1' -or
                        $deleted.Count -ne 1 -or $deleted[0].Uri -notmatch '/fake-app-1$' -or
                        ($receipt.Calls.Uri -match '/fake-app-1/.*/files$') -or
                        ($receipt.Finalized -join ',') -ne $expected -or $receipt.FilesStarted -ne (2 - [int]$silent)) {
                        throw "$label exit $code : $log"
                    }
                }
            }
        }
    }

    $message = 'Installer file transferred. Intune still has to process it.'
    foreach ($localMode in $false,$true) {
        $directory = Join-Path $root "transfer-$localMode"
        $null = [IO.Directory]::CreateDirectory($directory)
        $options = @()
        if ($localMode) { $options += '-LocalFile' }
        $log = & $executable -NoProfile -File $child commit-error $directory @options 2>&1 | Out-String -Width 4096
        if ($LASTEXITCODE -ne 1 -or $log -notmatch 'FAKE commit rejected' -or
            ($log.Contains('Local File Upload Mode') -ne $localMode) -or
            [regex]::Matches($log, [regex]::Escape($message)).Count -ne 1 -or
            $log.IndexOf($message) -gt $log.IndexOf('FAKE commit rejected') -or
            $log -match 'Upload completed|Successfully uploaded|Upload successful|operations? completed successfully') {
            throw "Misleading transfer log (local=$localMode): $log"
        }

        # A downstream statement failure interrupts the pipeline before commit.
        Remove-Item "$directory/receipt.json"
        $reader = @'
param($child,$directory,$localMode,$message)
$ErrorActionPreference = 'Continue'
& $child success $directory -LocalFile:$localMode 6>&1 | ForEach-Object {
    if ("$_".Contains($message)) { '{' | ConvertFrom-Json }
}
"Next command: $?"
'@
        $ps = [powershell]::Create()
        $log = $ps.AddScript($reader).AddArgument($child).AddArgument($directory).AddArgument($localMode).AddArgument($message).Invoke()
        $readerErrors = @($ps.Streams.Error | Where-Object { $_.InvocationInfo.MyCommand.Name -eq 'ConvertFrom-Json' })
        $ps.Dispose()
        $receipt = Get-Content "$directory/receipt.json" -Raw | ConvertFrom-Json
        if ($log -notcontains 'Next command: False' -or $readerErrors.Count -ne 1 -or $receipt.UploadCalls -ne 1 -or
            ($receipt.Calls.Uri -match '/commit$') -or $receipt.Disconnected) {
            throw "Unexpected reader failure (local=$localMode): $log $readerErrors"
        }
    }

    foreach ($scenario in @('create-rejection','missing-app-id','missing-version-id','missing-file-id',
        'content-error','existing-content-error','commit-error','commit-state-failure','poll-error','post-commit-poll-error','patch-error','mixed',
        'missing-second-id','success','discovery-failure','held','failure-held','noninteractive','noninteractive-second-failure','optional-error',
        'final-failed-uncommitted','final-existing-failed','final-failed-committed','final-pending','final-pending-success','final-timedout',
        'final-read-error','final-missing','final-null','final-string-false','final-numeric-zero',
        'final-success','final-success-false','final-success-no-flag','final-cleanup-error')) {
        $directory = Join-Path $root $scenario
        [IO.Directory]::CreateDirectory($directory) | Out-Null
        $output = & $executable -NoLogo -NoProfile -File $child -Scenario $scenario -FixtureDirectory $directory 2>&1 | Out-String
        $code = $LASTEXITCODE
        $receipt = Get-Content -LiteralPath (Join-Path $directory 'receipt.json') -Raw | ConvertFrom-Json
        $expected = if ($scenario -in @('success','optional-error','final-success','final-success-no-flag','final-pending-success')) { 0 } elseif ($scenario -eq 'held') { 2 } else { 1 }
        if ($code -ne $expected) { throw "$scenario exit $code instead of $expected : $output" }
        if ($scenario -in 'mixed', 'held' -and $output -notmatch 'assignment warnings for Fixture app') {
            throw "$scenario lost the assignment summary before exiting."
        }
        if ($receipt.ZeroSize) { throw "$scenario registered an empty file size." }
        if ($receipt.Preference -ne $receipt.ExpectedPreference) { throw "$scenario changed caller error preference." }
        if ($receipt.LocalCleanup.Count -ne $receipt.FilesStarted) { throw "$scenario skipped finally cleanup." }
        if (@($receipt.Calls | Where-Object Uri -Match 'mobileApps//|contentVersions//|files//').Count) { throw "$scenario made a dependent request with an empty ID." }
        if ($expected -ne 0 -and $output.Contains('All operations completed successfully!')) { throw "$scenario printed false overall success." }
        $deletes = @($receipt.Calls | Where-Object Method -eq 'DELETE')
        if ($scenario -in @('missing-version-id','missing-file-id','content-error','poll-error','final-failed-uncommitted','final-cleanup-error')) {
            if ($deletes.Count -ne 1 -or $deletes[0].Uri -notmatch '/fake-app-1$') { throw "$scenario did not clean only the new incomplete app." }
        }
        elseif ($deletes.Count) { throw "$scenario deleted an existing/committed/uncreated app." }
        if ($scenario -in @('create-rejection','missing-app-id','failure-held','noninteractive')) {
            if ($receipt.Calls.Count -ne 1 -or $output.Contains('App created successfully')) { throw "$scenario continued after failed creation." }
        }
        if ($scenario -eq 'mixed' -and ($receipt.Finalized -join ',') -ne 'Fake app 2') { throw 'Mixed batch did not process the good app.' }
        if ($scenario -in @('commit-error','poll-error') -and @($receipt.Calls | Where-Object Method -eq 'GET').Count -ne 1) { throw "$scenario continued polling after a rejected critical request." }
        if ($scenario -eq 'commit-state-failure' -and @($receipt.Calls | Where-Object Uri -Match '/commit$').Count -ne 11) { throw 'Existing commit retry bound changed.' }
        if ($scenario -eq 'missing-second-id' -and ($receipt.Finalized -join ',') -ne 'Fake app 1') { throw 'Second app reused a stale ID.' }
        if ($scenario -eq 'discovery-failure' -and ($receipt.Finalized.Count -ne 1 -or
            !$output.Contains('Skipped unresolved apps: Skipped app') -or !$output.Contains('Fake app 1 (version 1.0) was uploaded'))) {
            throw 'An earlier discovery failure or the completed upload was lost in the summary.'
        }
        if ($scenario -eq 'success' -and ($receipt.Finalized.Count -ne 1 -or -not $output.Contains('All operations completed successfully!'))) { throw 'Successful upload reporting regressed.' }
        if ($scenario -eq 'noninteractive' -and $receipt.FilesStarted -ne 1) { throw 'Noninteractive failure did not stop immediately.' }
        if ($scenario -like 'noninteractive*' -and -not $receipt.Disconnected) { throw 'Noninteractive failure skipped disconnect.' }
        if ($scenario -eq 'noninteractive-second-failure' -and ($receipt.FilesStarted -ne 2 -or ($receipt.Finalized -join ',') -ne 'Fake app 1' -or -not $output.Contains('Fake app 1 (version 1.0) was uploaded'))) { throw 'Noninteractive failure lost the earlier successful summary or processed another app.' }
        if ($scenario -eq 'failure-held' -and $output.Contains('other selected updates completed')) { throw 'Held message masked a failed upload.' }
        if ($scenario -like 'final-*') {
            # Include the storage lookup, then observe pending commits without resubmitting.
            $expectedReads = switch ($scenario) { 'final-pending' { 91 } 'final-pending-success' { 13 } default { 12 } }
            if (@($receipt.Calls | Where-Object Uri -Match '/commit$').Count -ne 11 -or
                @($receipt.Calls | Where-Object Method -eq 'GET' | Where-Object Uri -Match '/files/').Count -ne $expectedReads -or
                @($receipt.Calls | Where-Object Method -eq 'GET' | Where-Object Uri -Match '/files/' | Select-Object -ExpandProperty Uri -Unique).Count -ne 1 -or
                $receipt.UploadCalls -ne 1 -or $receipt.SleepSeconds[11] -ne 10) {
                throw "$scenario changed the commit budget or the expected reconciliation reads."
            }
            if ($expected -eq 0 -and $receipt.Finalized.Count -ne 1) { throw "$scenario failed to finalize observed success." }
            if ($expected -ne 0 -and $receipt.Finalized.Count) { throw "$scenario finalized unconfirmed content." }
        }
        if ($scenario -in 'patch-error','final-pending' -and
            $output -notmatch 'Assignments were not moved.*publishes later.*manually in Intune\. The next run will not move them\.') { throw "$scenario missing assignment advice." }
        if ($scenario -eq 'final-cleanup-error' -and (-not $output.Contains('Could not remove incomplete app entry') -or $output.Contains('Incomplete app entry removed'))) { throw 'Cleanup rejection was reported as success.' }
        if ($scenario -eq 'final-failed-uncommitted' -and $output.Contains('the app was retained')) { throw 'Successful cleanup was reported as retained.' }
    }
    Write-Host 'Upload failure reporting, file size and transfer message tests passed.'
}
finally { Remove-Item -LiteralPath $root -Recurse -Force }
