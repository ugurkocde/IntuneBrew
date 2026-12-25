$ErrorActionPreference = 'Stop'
$source = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew_Runbook.ps1') -Raw
$ast = [Management.Automation.Language.Parser]::ParseInput($source, [ref]$null, [ref]$null)
# Keep discovery, version comparison, assignment handling and the entire upload loop.
# Omit authentication, Automation settings and all external I/O implementations.
$functions = foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -notin 'EncryptFile','Clear-MemoryAggressively','UploadFileToAzureStorage',
        'Add-IntuneAppLogo','Get-GitHubAppInfo','Download-AppFile','Is-ValidUrl','Get-RunbookCveAssessment') {
        $node.Extent.Text
    }
}
$main = $source.Substring($source.IndexOf('# Retrieve Intune app versions'))
# Skip sandbox memory housekeeping, which otherwise forces dozens of full collections.
$main = $main -replace "(?m)^ +\[System.GC\]::(Collect|WaitForPendingFinalizers)\(\)", ""
$root = Join-Path ([IO.Path]::GetTempPath()) ('runbook-entry-' + [guid]::NewGuid())
$production = Join-Path $root 'run.ps1'

# A fresh script scope per invocation isolates exit 0 and script variables. Only the
# simulated service survives. No child shell, Graph modules or credentials needed.
$worker = {
    param($root, $production, $service, $fault)
    $supportedApps = [pscustomobject]$service.catalog
    $githubJsonUrls = @($supportedApps.PSObject.Properties.Value)
    if ($service.second) { $githubJsonUrls += 'Second' }
    $createdHere = @{}
    $MaxAppsPerRun = $service.limit
    $UseExistingIntuneApp = $service.inPlace
    $CopyAssignments = !$service.noCopy
    function Disconnect-MgGraph {}
    function Clear-MemoryAggressively {}
    function Add-IntuneAppLogo {}
    function Start-Sleep {}
    function Is-ValidUrl { $true }
    function Get-RunbookCveAssessment {
        param($JsonUrl)
        $service.assessed += $JsonUrl
        if ($service.failAssessment -eq $JsonUrl) { throw 'Assessment failed' }
        @{ Held = $service.hold -and $JsonUrl -eq 'Second' }
    }
    function Get-PSDrive { @{ Free = 2GB } }
    function Invoke-WebRequest { @{ Headers = @{ 'Content-Length' = '10' } } }
    function Get-GitHubAppInfo {
        $name = $args[0]
        $service.reads += $name
        if ($name -eq $service.missing -and (!$service.recover -or @($service.reads -eq $name).Count -eq 1)) {
            switch ($service.failure) {
                'throw' { throw 'Manifest unavailable' }
                'noName' { return @{ bundleId = 'test.old'; version = '2' } }
                'noId' { return @{ name = $name; bundleId = ' '; version = '2' } }
                default { return $null }
            }
        }
        $version = if ($name -eq $service.other) { $service.otherVersion } else { $service.version }
        $bundle = if ($service.bundles[$name]) { $service.bundles[$name] }
        elseif ($name -eq 'Second') { 'test.second' } else { 'test.fixture' }
        @{ name = $name; version = $version; bundleId = $bundle; fileName = 'fixture.dmg'; url = $name }
    }
    function Download-AppFile {
        if ($app.Name -eq 'Second') { Fail-At 'download' }
        $path = Join-Path $args[3] 'fixture.dmg'
        $appFiles[$path] = $true
        $service.download = $args[0]
        [IO.File]::WriteAllText($path, $service.download)
        return $path
    }
    function Fail-At($stage) {
        if ($fault -eq $stage) { $service.hit = $stage; throw "Injected $stage failure" }
    }
    function EncryptFile {
        Fail-At 'encryption'
        $appFiles["$($args[0]).bin"] = $true
        [IO.File]::WriteAllText("$($args[0]).bin", "encrypted")
        return @{}
    }
    function UploadFileToAzureStorage { Fail-At 'blocks' }
    function Invoke-MgGraphRequest {
        [CmdletBinding()]
        param($Method, $Uri, $Body, $ContentType)
        $route = "$Method " + ($Uri -replace '^.*/mobileApps','')
        if ($Method -ne "GET") { $service.writes += $route }
        if ($Uri -like "*/groups/*") { return @{ displayName = "Excluded" } }
        switch -Regex ($route) {
            '^GET (\?|$)' {
                $items = @($service.apps.Values)
                if ($Uri -match "displayName eq '([^']+)'") { $items = @($items | Where-Object displayName -eq $Matches[1]) }
                return @{ value = $items }
            }
            "^GET /([^/]+)$" { return $service.apps[$Matches[1]] }
            '^POST $' {
                $payload = $Body | ConvertFrom-Json
                $service.created++
                $id = "new$($service.created)"
                $createdHere[$id] = $true
                $service.apps[$id] = @{
                    id = $id; displayName = $payload.displayName; primaryBundleVersion = $payload.primaryBundleVersion
                    "@odata.type" = $payload."@odata.type"; primaryBundleId = $payload.primaryBundleId
                    notes = $payload.notes; isAssigned = $false
                    committedContentVersion = $null; publishingState = 'notPublished'
                }
                $service.assignments[$id] = @()
                return @{ id = $id }
            }
            '^DELETE /([^/]+)$' {
                if (!$createdHere.ContainsKey($Matches[1])) {
                    $service.unexpected = "Refused DELETE of earlier entry $($Matches[1])"
                    throw $service.unexpected
                }
                Fail-At 'delete'
                $service.apps.Remove($Matches[1])
                $service.assignments.Remove($Matches[1])
                return
            }
            '^POST /([^/]+)/[^/]+/contentVersions$' {
                if ($fault -eq 'delete') { throw 'Injected content failure' }
                Fail-At 'content'
                $cv = "cv$($service.files.Count + 1)"
                $service.files[$cv] = @{ app = $Matches[1]; state = 'none'; source = $service.download }
                return @{ id = $cv }
            }
            '^POST .*/files$' { Fail-At 'file'; return @{ id = 'f' } }
            '^POST .*/(cv\d+)/files/f/commit$' {
                $service.files[$Matches[1]].state = 'pending'
                return
            }
            '^GET .*/(cv\d+)/files/f$' {
                $file = $service.files[$Matches[1]]
                if ($file.state -eq 'none') {
                    if ($fault -eq 'storage') {
                        $service.hit = $fault
                        return @{ uploadState = 'azureStorageUriRequestPending' }
                    }
                    return @{ uploadState = 'azureStorageUriRequestSuccess'; azureStorageUri = 'fixture' }
                }
                Fail-At 'unknown'
                if ($fault -eq 'timeout') {
                    $service.hit = $fault
                    return @{ uploadState = 'commitFileTimedOut' }
                }
                if ($fault -eq 'refused') {
                    $service.hit = $fault
                    $file.state = 'failed'
                    return @{ uploadState = 'commitFileFailed'; isCommitted = $false }
                }
                $file.state = 'committed'
                return @{ uploadState = 'commitFileSuccess'; isCommitted = $true }
            }
            '^PATCH /([^/]+)$' {
                Fail-At 'patch'
                $entry = $service.apps[$Matches[1]]
                $payload = $Body | ConvertFrom-Json
                $cv = $payload.committedContentVersion
                if ($service.files[$cv].app -ne $entry.id -or $service.files[$cv].state -ne 'committed') {
                    $service.unexpected = "Invalid activation $cv"
                    throw $service.unexpected
                }
                $entry.committedContentVersion = $cv
                $entry.primaryBundleVersion = $payload.primaryBundleVersion
                $entry.publishingState = 'published'
                return
            }
            '^GET /([^/]+)/assignments$' { return @{ value = $service.assignments[$Matches[1]] } }
            '^GET /old/assignments/(.+)$' {
                $key = $Matches[1]
                return $service.assignments.old | Where-Object id -eq $key
            }
            '^DELETE /old/assignments/(.+)$' {
                $key = $Matches[1]
                $service.assignments.old = @($service.assignments.old | Where-Object id -ne $key)
                return
            }
            '^POST /([^/]+)/assign$' {
                Fail-At 'assign'
                $service.assignments[$Matches[1]] = @(($Body | ConvertFrom-Json).mobileAppAssignments)
                return
            }
            default { $service.unexpected = $route; throw "Unexpected request $route" }
        }
    }
    & $production *>&1
}

function Invoke-Fixture($fault = '') {
    $service.reads = @()
    $service.hit = ''
    $service.writes = @()
    $service.assessed = @()
    $shell.Commands.Clear()
    try {
        $null = $shell.AddScript($worker.ToString(), $true).AddArgument($root).AddArgument($production).AddArgument($service).AddArgument($fault)
        $job = $shell.BeginInvoke()
        if (!$job.AsyncWaitHandle.WaitOne(60000)) { $shell.Stop(); throw "$case timed out" }
        $log = $shell.EndInvoke($job) -join [Environment]::NewLine
        if ($shell.HadErrors -or $service.unexpected) { throw "$($shell.Streams.Error) $($service.unexpected) $log" }
        if ($fault -notin 'unknown','patch','timeout' -or $service.inPlace) {
            Check ($log -notmatch 'Kept entry') 'unexpected retention message'
        }
        $history.Add("$($service.apps.Count) apps, $($service.writes.Count) writes")
        return $log
    }
    finally { $shell.Streams.ClearStreams() }
}

function New-Service {
    @{
        bundles = @{}
        catalog = [ordered]@{ fixture = 'Fixture' }
        apps = @{ old = @{ id = 'old'; displayName = 'Fixture'; primaryBundleVersion = '1'
            '@odata.type' = '#microsoft.graph.macOSDmgApp'; primaryBundleId = 'test.fixture'
            committedContentVersion = '1'; publishingState = 'published' } }
        assignments = @{ old = @(
            @{ id = 'a'; intent = 'required'
                # Opaque assignment settings must round-trip without type conversion.
                settings = @{ '@odata.type' = '#fixture.settings'; option = $true }
                target = @{
                '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget'
                deviceAndAppManagementAssignmentFilterType = 'include'
                deviceAndAppManagementAssignmentFilterId = 'filter' } }
            @{ id = 'b'; intent = 'required'; target = @{
                '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget'; groupId = 'excluded' } }
        ) }
        limit = 10; version = "2"; files = @{}; created = 0; inPlace = $false
    }
}

function Get-Snapshot($value) {
    ConvertTo-Json -InputObject $value -Depth 10 -Compress
}

function Check($condition, $reason) {
    if (!$condition) { $issues.Add($reason) }
}

function Check-Update($log, $id, $count = 2) {
    $entry = $service.apps[$id]
    Check ($log -match 'Successfully processed Fixture' -and $log -match 'All operations completed successfully') 'success report'
    Check ($service.apps.Count -eq $count -and (Get-Snapshot $service.apps.old) -ceq $old) 'old app or count'
    Check ($entry.primaryBundleVersion -eq $service.version -and $entry.publishingState -eq 'published' -and
        $entry.committedContentVersion -eq "cv$($service.files.Count)" -and
        $service.files[$entry.committedContentVersion].state -eq 'committed') 'active target version'
    $copied = $service.assignments[$id]
    $include = $copied | Where-Object { $_.target.'@odata.type' -eq '#microsoft.graph.allDevicesAssignmentTarget' }
    $exclude = $copied | Where-Object { $_.target.'@odata.type' -eq '#microsoft.graph.exclusionGroupAssignmentTarget' }
    Check (!$service.assignments.old.Count -and $copied.Count -eq 2 -and
        $include.intent -eq 'required' -and $exclude.intent -eq 'required' -and $exclude.target.groupId -eq 'excluded' -and
        $include.target.deviceAndAppManagementAssignmentFilterType -eq 'include' -and
        $include.target.deviceAndAppManagementAssignmentFilterId -eq 'filter' -and
        $include.settings.'@odata.type' -eq '#fixture.settings' -and
        $include.settings.option -eq $true) 'assignment migration'
}

function Check-Skip {
    $before = Get-Snapshot @($service.apps, $service.assignments)
    $log = Invoke-Fixture
    Check (!$service.writes.Count -and $log -match 'No updates available' -and
        (Get-Snapshot @($service.apps, $service.assignments)) -ceq $before) 'expected unchanged current app'
}

function Add-SecondApp {
    $service.second = $true
    $service.apps.second = $service.apps.old.Clone()
    $service.apps.second.id = 'second'
    $service.apps.second.displayName = 'Second'
    $service.apps.second.primaryBundleId = 'test.second'
    $service.assignments.second = @()
}

function Check-Report($log, $published = $true, $idList = @('new1','extra')) {
    $name = $service.catalog.Values[0]
    Check ($log -notmatch "Failed uploads:|All operations completed successfully|All apps are up-to-date|$name is up to date|Successfully processed $name") 'misleading result'
    $parts = $log -split 'Apps not updated because of unpublished entries:'
    Check ($parts.Count -eq 2) 'summary'
    foreach ($part in $parts) {
        if ($published) {
            Check ($part -match 'next run will upload again' -and $part -notmatch 'IntuneBrew.ps1') 'retry advice'
        } else {
            Check ($part -match 'No published entry' -and $part -match 'only updates apps that are already in Intune' -and
                $part -match 'upload the app again with IntuneBrew.ps1' -and $part -notmatch 'next run will upload again') 'manual upload advice'
        }
        foreach ($id in $idList) {
            $entry = $service.apps[$id]
            if (!$entry) { continue }
            Check ($part -match "$name is NOT updated. Version $($entry.primaryBundleVersion), entry $id, state $($entry.publishingState)" -and
                $part -match 'Check the entry in Intune' -and $part -match 'no other upload of this app is running and the entry is not needed, delete it' -and
                ($entry.displayName -eq $name -or $part.Contains($entry.displayName)) -and
                ($entry.publishingState -ne 'processing' -or $part -match 'wait for the next run first')) "diagnostic $id"
        }
    }
}

function Check-Blocked($published = $true) {
    $before = Get-Snapshot @($service.apps, $service.assignments, $service.files)
    foreach ($run in 2,3) {
        $log = Invoke-Fixture
        Check (!$service.writes.Count -and $service.created -eq 1 -and
            (Get-Snapshot @($service.apps, $service.assignments, $service.files)) -ceq $before) "run $run mutated draft"
        Check-Report $log $published
    }
}

$shell = [PowerShell]::Create()
$null = New-Item -ItemType Directory -Path $root
try {
    Set-Content -LiteralPath $production -Value ($functions + $main) -Encoding utf8
    $null = $shell.AddCommand('Set-Location').AddParameter('LiteralPath', $root).Invoke()
    if ($shell.HadErrors) { throw $shell.Streams.Error }
    $failures = @()
    $faults = 'content','file','encryption','storage','blocks','refused','unknown','patch','timeout'
    $blocked = 'processing','type','bundle','multiple','manual','assigned','blockedInPlace','limited','held','unpublishedOnly','sharedOlder'
    $prior = 'late','older','renamed','publishedLater'
    $shared = 'firefox','firefoxInPlace','corpFirefox','catalogPairs','processingOlder'
    $conflicts = 'copy','noCopy','inPlaceCopy','inPlaceNoCopy','classicPresent','conflictLimit','renameClassic','uploadCurrent'
    $corrected = 'corrected','office','noBundle','sameBundleCase','currentConflict','rightEntry'
    $partial = 'missingOwner','missingUnrelated','noName','noId','emptyEntryId','currentPartial','rightPartial',
        'classicCopy','classicInPlace','officeCopy','officeInPlace','classicRetry','officeRetry','officePartial',
        'recoveredApp','assessmentError','throw'
    $fallback = 'Count','Length','!!!','Fixture!'
    foreach ($case in ($faults + $blocked + $prior + $shared + $conflicts + $corrected + $fallback + @('processingPublished','assign','inPlace','publishedPair','legacy','healthy','delete','secondFailure','onlyOlder','onlyOlderInPlace') + $partial)) {
        $service = New-Service
        $issues = [Collections.Generic.List[string]]::new()
        $history = [Collections.Generic.List[string]]::new()
        $old = Get-Snapshot $service.apps.old
        $assignments = Get-Snapshot $service.assignments.old
        if ($case -in $faults) {
            $retain = $case -in 'unknown','patch','timeout'
            $runs = if ($retain) { 1 } else { 1,2 }
            foreach ($run in $runs) {
                $log = Invoke-Fixture $case
                Check ($service.hit -eq $case -and $log -match 'Failed uploads: Fixture' -and
                    $log -notmatch 'Successfully processed Fixture') "run $run failure report"
                Check ((Get-Snapshot $service.apps.old) -ceq $old -and
                    (Get-Snapshot $service.assignments.old) -ceq $assignments) "run $run source"
                if ($retain) {
                    Check ($log.Contains('Kept entry new1 for Fixture (version 2). Intune may already have accepted the file. The next run checks this entry.')) 'retention message'
                    if ($case -eq 'timeout') { Check (@($service.writes -match '/commit$').Count -eq 11) 'timeout retries' }
                    $draft = $service.apps.new1
                    $expected = if ($case -eq 'patch') { 'committed' } else { 'pending' }
                    Check ($service.apps.Count -eq 2 -and $service.created -eq 1 -and
                        $draft.primaryBundleVersion -eq '2' -and $draft.publishingState -eq 'notPublished' -and
                        !$draft.committedContentVersion -and !$service.assignments.new1.Count -and
                        $service.files["cv$run"].state -eq $expected) "run $run retained draft"
                } else {
                    Check ($service.apps.Count -eq 1 -and $service.created -eq $run -and
                        "DELETE /new$run" -in $service.writes) "run $run cleanup"
                    if ($case -eq 'refused') {
                        Check ($service.files["cv$run"].state -eq 'failed') "run $run final refusal read"
                    }
                }
            }
            if ($retain) {
                Check-Blocked
            } else {
                Check-Update (Invoke-Fixture) 'new3'
                Check ($service.created -eq 3) 'unexpected creation count'
                Check-Skip
            }
        }
        elseif ($case -eq 'delete') {
            $log = Invoke-Fixture 'delete'
            Check ($service.hit -eq 'delete' -and $log -match 'Failed uploads: Fixture' -and
                $log -match 'Failed to delete.*new1.*may still be in Intune' -and $service.apps.new1) 'cleanup failure'
            Check-Blocked
        }
        elseif ($case -eq 'secondFailure') {
            Add-SecondApp
            $log = Invoke-Fixture 'download'
            Check ($service.hit -eq 'download' -and $log -match 'Failed uploads: Second' -and
                $log -match 'Successfully processed Fixture' -and $service.created -eq 1 -and
                $service.apps.new1.publishingState -eq 'published' -and $service.assignments.new1.Count -eq 2 -and
                'DELETE /new1' -notin $service.writes) 'first entry lost'
        }
        elseif ($case -in $blocked -or $case -in $prior) {
            $first = Invoke-Fixture 'unknown'
            Check ($first -match 'Failed uploads: Fixture' -and $service.apps.Count -eq 2) 'seed'
            $draft = $service.apps.new1
            switch ($case) {
                'blockedInPlace' { $service.inPlace = $true }
                'unpublishedOnly' {
                    $service.apps.Remove('old')
                    $draft.displayName = 'Corp Fixture'
                }
                'sharedOlder' {
                    $service.catalog = [ordered]@{ qgis = 'QGIS'; qgis_ltr = 'QGIS LTR' }
                    $service.apps.old.displayName = $service.other = 'QGIS LTR'
                    $service.otherVersion = '1'
                    $draft.displayName = 'QGIS'
                    $old = Get-Snapshot $service.apps.old
                }
                'held' { Add-SecondApp; $service.hold = $true }
                'limited' {
                    Add-SecondApp
                    $service.limit = 1
                }
                'processing' { $draft.publishingState = 'processing' }
                'older' { $service.version = '3' }
                'renamed' {
                    $service.apps.old.displayName = 'Corp Fixture'
                    $old = Get-Snapshot $service.apps.old
                }
                'publishedLater' {
                    $service.files.cv1.state = 'committed'
                    $draft.committedContentVersion = 'cv1'
                    $draft.publishingState = 'published'
                }
                'type' { $draft.'@odata.type' = '#microsoft.graph.macOSPkgApp' }
                'bundle' { $draft.primaryBundleId = 'other.fixture' }
                'manual' { $draft.notes = 'Created by the administrator' }
                'assigned' { $service.assignments.new1 = @($service.assignments.old[0]) }
                'multiple' {
                    $service.apps.extra = $draft.Clone()
                    $service.apps.extra.id = 'extra'
                    $service.assignments.extra = @()
                }
                'late' { $service.files.cv1.state = 'committed' }
            }
            if ($case -eq 'publishedLater') {
                Check-Skip
                Check-Skip
            } elseif ($case -in 'older','renamed') {
                if ($case -eq 'renamed') { Check-Blocked }
                $service.version = '3'
                $before = Get-Snapshot @($draft, $service.assignments.new1, $service.files.cv1)
                Check-Update (Invoke-Fixture) 'new2' 3
                Check ($service.created -eq 2 -and $service.files.cv2.app -eq 'new2' -and
                    (Get-Snapshot @($service.apps.new1, $service.assignments.new1, $service.files.cv1)) -ceq $before) 'changed older entry'
                Check-Skip
            } elseif ($case -eq 'held') {
                $log = Invoke-Fixture
                Check (!$service.writes.Count -and $log -match 'Skipping 1 security-held update') 'held exit'
                Check-Report $log
            } elseif ($case -eq 'unpublishedOnly') {
                Check-Blocked $false
            } elseif ($case -eq 'sharedOlder') {
                Check-Blocked $false
                $service.version = '3'
                $before = Get-Snapshot $draft
                $log = Invoke-Fixture
                Check ($log -match 'Successfully processed QGIS' -and $service.apps.new2.displayName -eq 'QGIS' -and
                    !$service.assignments.new2.Count -and (Get-Snapshot $service.apps.new1) -ceq $before -and
                    (Get-Snapshot $service.apps.old) -ceq $old -and (Get-Snapshot $service.assignments.old) -ceq $assignments) 'QGIS LTR source'
            } elseif ($case -eq 'limited') {
                $before = Get-Snapshot @($service.apps.new1, $service.apps.old, $service.assignments.old)
                $log = Invoke-Fixture
                Check-Report $log
                Check ($log -match 'Successfully processed Second' -and $service.created -eq 2 -and
                    $service.apps.new2.displayName -eq 'Second' -and $service.apps.new2.publishingState -eq 'published' -and
                    (Get-Snapshot @($service.apps.new1, $service.apps.old, $service.assignments.old)) -ceq $before -and
                    !($service.writes -match '/(new1|old)')) 'available slot'
            } else {
                Check-Blocked
            }
        }
        elseif ($case -in $conflicts) {
            $service.apps.old.displayName = 'ChatGPT'
            $service.apps.old.primaryBundleId = 'COM.OPENAI.CHAT'
            $service.bundles = @{ ChatGPT = 'com.openai.codex'; 'ChatGPT Classic' = 'com.openai.chat' }
            $service.catalog = if ($case -in 'noCopy','inPlaceCopy') {
                [ordered]@{ chatgpt_classic = 'ChatGPT Classic'; chatgpt = 'ChatGPT' }
            } else {
                [ordered]@{ chatgpt = 'ChatGPT'; chatgpt_classic = 'ChatGPT Classic' }
            }
            $service.noCopy = $case -in 'noCopy','inPlaceNoCopy'
            $service.inPlace = $case -in 'inPlaceCopy','inPlaceNoCopy'
            if ($case -eq 'classicPresent') {
                $service.apps.other = $service.apps.old.Clone()
                $service.apps.other.id = 'other'
                $service.apps.other.displayName = 'ChatGPT Classic'
                $service.apps.other.primaryBundleVersion = '2'
            }
            if ($case -eq 'conflictLimit') { Add-SecondApp; $service.limit = 1 }
            $before = Get-Snapshot @($service.apps, $service.assignments)
            foreach ($run in 1,2) {
                $log = Invoke-Fixture
                $parts = $log -split 'Apps not updated because of conflicting bundle IDs:'
                Check ($parts.Count -eq 2 -and $log -notmatch 'Failed uploads:|All operations completed successfully|All apps are up-to-date|ChatGPT is up to date|No updates available') 'conflict summary'
                foreach ($part in $parts) {
                    Check ($part -match 'ChatGPT is NOT updated. Entry old has the bundle ID com.openai.chat, which belongs to ChatGPT Classic in the catalog.' -and
                        $part -match 'To keep ChatGPT Classic, rename the entry to ChatGPT Classic' -and
                        $part -match 'To change to ChatGPT, upload it with IntuneBrew.ps1 and set the assignments yourself') 'conflict advice'
                }
                Check ('ChatGPT' -notin $service.assessed) 'unexpected CVE check'
                if ($case -eq 'conflictLimit' -and $run -eq 1) {
                    Check ($log -match 'Successfully processed Second' -and $service.created -eq 1 -and
                        $service.apps.new1.displayName -eq 'Second' -and !($service.writes -match '/old') -and
                        (Get-Snapshot $service.assignments.old) -ceq $assignments) 'conflict consumed slot'
                    $before = Get-Snapshot @($service.apps, $service.assignments)
                } else {
                    Check (!$service.writes.Count -and (Get-Snapshot @($service.apps, $service.assignments)) -ceq $before) 'conflict changed tenant'
                }
            }
            if ($case -eq 'renameClassic') {
                $service.apps.old.displayName = 'ChatGPT Classic'
                $log = Invoke-Fixture
                Check ($log -notmatch 'NOT updated' -and $log -match 'Successfully processed ChatGPT Classic' -and
                    $service.files.cv1.source -eq 'ChatGPT Classic' -and $service.assignments.new1.Count -eq 2 -and
                    !$service.assignments.old.Count) 'rename recovery'
            } elseif ($case -eq 'uploadCurrent') {
                $service.apps.current = $service.apps.old.Clone()
                $service.apps.current.id = 'current'
                $service.apps.current.primaryBundleVersion = '2'
                $service.apps.current.primaryBundleId = 'com.openai.codex'
                $log = Invoke-Fixture
                Check (!$service.writes.Count -and $log -notmatch 'NOT updated' -and $log -match 'No updates available') 'manual recovery'
            }
        }
        elseif ($case -in $partial) {
            $service.apps.old.primaryBundleId = 'test.old'
            $service.inPlace = $case -like '*InPlace'
            $service.noCopy = $service.inPlace
            $service.recover = $case -in 'classicRetry','officeRetry','recoveredApp'
            $service.failure = $case
            $key = 'unrelated'
            if ($case -like 'classic*') {
                $service.apps.old.displayName = 'ChatGPT'
                $service.apps.old.primaryBundleId = 'com.openai.chat'
                $service.catalog = [ordered]@{ chatgpt = 'ChatGPT'; chatgpt_classic = 'ChatGPT Classic' }
                $service.bundles = @{ ChatGPT = 'com.openai.codex'; 'ChatGPT Classic' = 'com.openai.chat' }
                $key = 'chatgpt_classic'
            }
            elseif ($case -like 'office*') {
                $service.apps.old.displayName = 'Microsoft Office'
                $service.apps.old.primaryBundleId = 'com.microsoft.autoupdate2'
                $service.catalog = [ordered]@{ microsoft_office = 'Microsoft Office'; microsoft_teams = 'Microsoft Teams'; microsoft_office_businesspro = 'Microsoft Office BusinessPro' }
                $service.bundles = @{ 'Microsoft Office' = 'com.microsoft.Office365'; 'Microsoft Teams' = 'com.microsoft.autoupdate2'; 'Microsoft Office BusinessPro' = 'COM.MICROSOFT.AUTOUPDATE2' }
                if ($case -ne 'officePartial') { $key = 'microsoft_office_businesspro' }
            }
            elseif ($case -eq 'missingOwner') {
                $key = 'owner'
                $service.catalog.owner = 'Owner'
                $service.bundles.Owner = 'test.old'
            }
            elseif ($case -eq 'recoveredApp') { $key = 'fixture' }
            elseif ($case -eq 'emptyEntryId') { $service.apps.old.primaryBundleId = '' }
            elseif ($case -eq 'rightPartial') { $service.apps.old.primaryBundleId = 'test.fixture' }
            elseif ($case -eq 'currentPartial') { $service.apps.old.primaryBundleVersion = '2' }
            elseif ($case -eq 'assessmentError') { $service.failAssessment = 'Fixture'; $key = $null }

            if ($key -eq 'unrelated') { $service.catalog.unrelated = 'Other App' }
            if ($key) { $service.missing = $service.catalog[$key] }
            $name = $service.apps.old.displayName
            $old = Get-Snapshot $service.apps.old
            Add-SecondApp
            $service.apps.second.primaryBundleVersion = '1'
            $log = Invoke-Fixture
            $expected = @($service.catalog.Values) + 'Second'
            if ($key) { $expected += $service.missing }
            Check (($service.reads -join ',') -eq ($expected -join ',')) 'manifest read order'
            Check ($log -match 'Successfully processed Second' -and 'Second' -in $service.files.Values.source) 'other update'
            if ($case -in 'officeRetry','officePartial','rightPartial','emptyEntryId','recoveredApp') {
                $target = @($service.apps.Values | Where-Object { $_.displayName -eq $name -and $_.id -ne 'old' })
                Check ($log -notmatch 'NOT updated' -and $target.Count -eq 1 -and $target[0].publishingState -eq 'published' -and
                    $service.assignments[$target[0].id].Count -eq 2 -and !$service.assignments.old.Count) 'expected migration'
            }
            else {
                Check ((Get-Snapshot $service.apps.old) -ceq $old -and (Get-Snapshot $service.assignments.old) -ceq $assignments -and
                    !($service.writes -match ' /old/') -and $service.files.Count -eq 1 -and
                    $service.created -eq [int](!$service.inPlace)) 'unexpected change'
                if ($case -eq 'classicRetry') {
                    Check ($log -match 'To keep ChatGPT Classic, rename the entry to ChatGPT Classic') 'normal conflict'
                }
                elseif ($case -in 'currentPartial','assessmentError') {
                    Check ($log -notmatch 'NOT updated' -and (($name -in $service.assessed) -eq ($case -eq 'assessmentError'))) 'candidate handling'
                }
                else {
                    $message = "$name is NOT updated. The catalog could not be read completely (missing: $key). Nothing was changed for this app. The next run will check again."
                    Check ($log.Contains($message) -and $log -notmatch 'rename|upload it|upload the app' -and
                        $name -notin $service.assessed) 'incomplete catalog warning'
                }
            }
        }
        elseif ($case -in $corrected) {
            $service.apps.old.primaryBundleId = 'test.old'
            switch ($case) {
                'office' {
                    $service.apps.old.displayName = 'Microsoft Office'
                    $service.apps.old.primaryBundleId = 'com.microsoft.autoupdate2'
                    $service.catalog = [ordered]@{ microsoft_office = 'Microsoft Office'; microsoft_teams = 'Microsoft Teams'; microsoft_office_businesspro = 'Microsoft Office BusinessPro' }
                    $service.bundles = @{ 'Microsoft Office' = 'com.microsoft.Office365'; 'Microsoft Teams' = 'com.microsoft.autoupdate2'; 'Microsoft Office BusinessPro' = 'COM.MICROSOFT.AUTOUPDATE2' }
                }
                'noBundle' { $service.apps.old.Remove('primaryBundleId') }
                'sameBundleCase' { $service.apps.old.primaryBundleId = 'TEST.FIXTURE' }
                { $_ -in 'currentConflict','rightEntry' } {
                    $service.catalog.owner = 'Owner'
                    $service.bundles.Owner = 'test.old'
                    if ($case -eq 'currentConflict') { $service.apps.old.primaryBundleVersion = '2' }
                    if ($case -eq 'rightEntry') {
                        $service.apps.extra = $service.apps.old.Clone()
                        $service.apps.extra.id = 'extra'
                        $service.apps.extra.primaryBundleVersion = '0'
                        $service.apps.old.primaryBundleId = 'test.fixture'
                    }
                }
            }
            $log = Invoke-Fixture
            Check ($log -notmatch 'NOT updated') 'unexpected conflict'
            if ($case -eq 'currentConflict') {
                Check (!$service.writes.Count -and !$service.assessed.Count) 'current entry changed'
            } else {
                Check ($service.created -eq 1 -and $service.apps.new1.displayName -eq $service.apps.old.displayName -and
                    $service.apps.new1.publishingState -eq 'published' -and $service.assignments.new1.Count -eq 2 -and
                    !$service.assignments.old.Count) 'corrected bundle update'
            }
        }
        elseif ($case -in $fallback) {
            $service.apps.old.displayName = $case
            $old = Get-Snapshot $service.apps.old
            Check-Update (Invoke-Fixture) 'new1'
        }
        elseif ($case -eq 'processingPublished') {
            $service.apps.extra = $service.apps.old.Clone()
            $service.apps.extra.id = 'extra'
            $service.apps.extra.publishingState = 'processing'
            $service.apps.extra.primaryBundleVersion = '2'
            $service.version = '3'
            $before = Get-Snapshot $service.apps.extra
            Check-Update (Invoke-Fixture) 'new1' 3
            Check ((Get-Snapshot $service.apps.extra) -ceq $before) 'changed processing entry'
        }
        elseif ($case -eq 'processingOlder') {
            $service.apps.old.publishingState = 'processing'
            $before = Get-Snapshot @($service.apps, $service.assignments)
            $log = Invoke-Fixture
            Check (!$service.writes.Count -and (Get-Snapshot @($service.apps, $service.assignments)) -ceq $before) 'processing entry changed'
            Check-Report $log $false @('old')
        }
        elseif ($case -eq 'catalogPairs') {
            # Exercise each shared bundle in both directions using the published catalog keys.
            $index = Get-Content (Join-Path $PSScriptRoot '../supported_apps.json') -Raw | ConvertFrom-Json -AsHashtable
            $bundles = @{}
            foreach ($key in @($index.Keys)) {
                $path = "$PSScriptRoot/../Apps/$key.json"
                $manifest = [IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable
                if ($manifest.bundleId) { $bundles[$manifest.bundleId] += @($key) }
                $index[$key] = $manifest.name
            }
            $checked = 0
            foreach ($keys in $bundles.Values) {
                if ($keys.Count -lt 2) { continue }
                foreach ($key in $keys) {
                    $service = New-Service
                    $service.catalog = [ordered]@{}
                    foreach ($peer in $keys) { $service.catalog[$peer] = $index[$peer] }
                    $service.apps.old.displayName = $service.other = $index[$key]
                    $service.otherVersion = '1'
                    Check-Skip
                    $checked++
                }
            }
            Check ($checked -gt 0) 'no shared bundle IDs found'
            Write-Host "Checked $checked supported names with shared bundle IDs."
        }
        elseif ($case -eq 'corpFirefox') {
            $service.catalog = [ordered]@{ mozilla_firefox = 'Mozilla Firefox' }
            $service.apps.old.displayName = 'Corp Firefox'
            $log = Invoke-Fixture
            Check ($log -match 'Successfully processed Mozilla Firefox' -and $service.files.cv1.source -eq 'Mozilla Firefox' -and
                $service.assignments.new1.Count -eq 2 -and !$service.assignments.old.Count) 'renamed Firefox'
        }
        elseif ($case -in 'firefox','firefoxInPlace') {
            $service.catalog = [ordered]@{ mozilla_firefox = 'Mozilla Firefox'; mozilla_firefox_esr = 'Mozilla Firefox ESR' }
            $service.inPlace = $case -eq 'firefoxInPlace'
            $service.apps.old.displayName = $service.other = 'Mozilla Firefox ESR'
            $service.otherVersion = '1'
            $service.version = '3'
            Check-Skip
            $service.otherVersion = '2'
            $log = Invoke-Fixture
            $id = if ($service.inPlace) { 'old' } else { 'new1' }
            Check ($log -match 'Successfully processed Mozilla Firefox ESR' -and $service.files.Count -eq 1 -and
                $service.files.cv1.app -eq $id -and $service.apps[$id].committedContentVersion -eq 'cv1' -and
                $service.files.cv1.source -eq 'Mozilla Firefox ESR' -and $service.apps[$id].primaryBundleVersion -eq '2' -and
                $service.apps[$id].displayName -eq 'Mozilla Firefox ESR' -and $service.assignments[$id].Count -eq 2 -and
                ($service.inPlace -or !$service.assignments.old.Count)) 'ESR update'
        }
        elseif ($case -in 'onlyOlder','onlyOlderInPlace') {
            $service.inPlace = $case -eq 'onlyOlderInPlace'
            $service.apps.old.publishingState = 'notPublished'
            $old = Get-Snapshot $service.apps.old
            $log = Invoke-Fixture
            Check ($log -match 'Successfully processed Fixture' -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments) 'older entry assignments or upload'
            if ($service.inPlace) {
                Check (!$service.created -and $service.apps.Count -eq 1 -and $service.files.cv1.app -eq 'old' -and
                    $service.apps.old.publishingState -eq 'published' -and $service.apps.old.primaryBundleVersion -eq '2' -and
                    $service.apps.old.committedContentVersion -eq 'cv1') 'expected in-place publication'
            } else {
                Check ($service.created -eq 1 -and $service.apps.Count -eq 2 -and $service.files.cv1.app -eq 'new1' -and
                    $service.apps.new1.publishingState -eq 'published' -and $service.apps.new1.primaryBundleVersion -eq '2' -and
                    !$service.assignments.new1.Count -and !($service.writes -match '/old') -and
                    (Get-Snapshot $service.apps.old) -ceq $old) 'expected independent publication'
            }
            Check-Skip
        }
        elseif ($case -eq 'inPlace') {
            $service.inPlace = $true
            $log = Invoke-Fixture 'blocks'
            Check ($log -match 'Failed uploads: Fixture' -and (Get-Snapshot $service.apps.old) -ceq $old -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments) 'in-place failure'
            $log = Invoke-Fixture
            Check ($log -match 'Updating Existing Intune App' -and $service.apps.Count -eq 1 -and !$service.created -and
                $service.apps.old.primaryBundleVersion -eq '2' -and $service.apps.old.committedContentVersion -eq 'cv2' -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments) 'in-place update'
            Check-Skip
        }
        elseif ($case -eq 'assign') {
            $log = Invoke-Fixture 'assign'
            Check ($service.hit -eq 'assign' -and $log -match 'Successfully processed Fixture' -and
                $log -match 'assignment warnings for Fixture' -and $service.apps.new1.committedContentVersion -eq 'cv1' -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments -and !$service.assignments.new1.Count) 'copy warning'
            Check-Skip
            Check-Skip
        }
        elseif ($case -eq 'healthy') {
            Check-Update (Invoke-Fixture) 'new1'
            Check-Skip
        }
        else {
            $service.apps.extra = $service.apps.old.Clone()
            $service.apps.extra.id = 'extra'
            $service.apps.extra.primaryBundleVersion = '2'
            $service.assignments.extra = @($service.assignments.old[0])
            if ($case -eq 'legacy') { $service.apps.extra.Remove('publishingState') }
            Check-Skip
            Check-Skip
        }
        Write-Host "$case | $($history -join ' -> ') | $($issues -join ', ')"
        if ($issues.Count) { $failures += $case }
    }
    if ($failures.Count) { throw "Runbook failed-entry regression: $($failures -join ', ')" }
}
finally { $shell.Dispose(); Remove-Item -LiteralPath $root -Force -Recurse }
