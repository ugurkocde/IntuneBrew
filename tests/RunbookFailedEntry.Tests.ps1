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
    $githubJsonUrls = @($service.catalog.Values)
    if ($service.second) { $githubJsonUrls += 'Second' }
    $createdHere = @{}
    $MaxAppsPerRun = $service.limit
    $UseExistingIntuneApp = $service.inPlace
    $CopyAssignments = !$service.noCopy
    function Disconnect-MgGraph {}
    function Clear-MemoryAggressively {}
    function Add-IntuneAppLogo {}
    function Start-Sleep {}
    function Is-ValidUrl { $args[0] -ne 'Invalid' }
    function Get-RunbookCveAssessment {
        param($JsonUrl, $CurrentVersion)
        $service.compared = $CurrentVersion
        $service.assessed += $JsonUrl
        if ($service.failAssessment -eq $JsonUrl) { throw 'Assessment failed' }
        @{ Held = $service.hold -and $JsonUrl -eq 'Second' }
    }
    function Get-PSDrive { @{ Free = 2GB } }
    function Invoke-WebRequest { @{ Headers = @{ 'Content-Length' = '10' } } }
    function Get-GitHubAppInfo {
        $name = $args[0]
        $service.reads += $name
        if ($name -eq 'Unavailable') { return $null }
        if ($name -eq 'Incomplete') { return @{ name = 'Fixture'; bundleId = 'test.fixture' } }
        if ($name -eq 'Blank') { return @{ name = '  '; version = '2'; bundleId = 'test.fixture' } }
        $version = if ($name -eq $service.other) { $service.otherVersion } else { $service.version }
        $bundle = if ($name -eq 'Second') { 'test.second' } else { 'test.fixture' }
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
                $items = @($service.apps.Values | Sort-Object id -Descending:([bool]$service.reverse))
                if ($Uri -match "displayName eq '([^']+)'") { $items = @($items | Where-Object displayName -eq $Matches[1]) }
                return @{ value = $items }
            }
            "^GET /([^/]+)$" {
                $read = $service.apps[$Matches[1]].Clone()
                $service.publicationReads++
                switch ($fault) {
                    'wrongVersion' { $read.committedContentVersion = 'stale' }
                    'unavailable' { throw 'Read-back unavailable' }
                    'failedPublication' { $read.publishingState = 'failed' }
                    'delayed' { if ($service.publicationReads -lt 3) { $read.publishingState = 'processing' } }
                }
                return $read
            }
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
            '^GET /([^/]+)/assignments$' { Fail-At 'sourceRead'; return @{ value = $service.assignments[$Matches[1]] } }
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
                foreach ($row in $service.assignments[$Matches[1]]) {
                    $row | Add-Member NoteProperty id ([guid]::NewGuid().ToString())
                }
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
        if ($fault -notin 'unknown','patch','timeout','wrongVersion','unavailable','failedPublication' -or $service.inPlace) {
            Check ($log -notmatch 'Kept entry') 'unexpected retention message'
        }
        $history.Add("$($service.apps.Count) apps, $($service.writes.Count) writes")
        return $log
    }
    finally { $shell.Streams.ClearStreams() }
}

function New-Service {
    @{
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
    Check ($log -notmatch "No updates available|Failed uploads:|All operations completed successfully|All apps are up-to-date|$name is up to date|Successfully processed $name") 'misleading result'
    $parts = $log -split 'Apps skipped during discovery:'
    Check ($parts.Count -eq 2) 'summary'
    foreach ($part in $parts) {
        if ($case -eq 'sharedOlder') {
            Check ($part.Contains('QGIS is NOT updated.') -and $part.Contains('No published entry') -and
                !$part.Contains('QGIS LTR is NOT updated.')) 'separate shared channels'
            continue
        }
        if ($case -in 'unpublishedOnly','renamed') {
            Check ($part.Contains("$name is NOT updated.") -and $part.Contains('cannot tell which entry to use') -and
                $part.Contains('Check the entries and assignments in Intune') -and $part -notmatch 'delete it') 'ambiguous match advice'
            foreach ($entry in $service.apps.Values) {
                Check ($part.Contains("'$($entry.displayName)' (entry $($entry.id), version $($entry.primaryBundleVersion), state $($entry.publishingState))")) 'entry details'
            }
            continue
        }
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
    $other = 'pairInPlaceTie','pairInPlaceUnordered','pairNoCopy','pairInPlaceUnknown','pairNoCopyUnknown','pair','pairRenamed','pairUnknown','pairInPlace','pairMultiple','pairReadError','pairDraft','pairOlderDraft','pairRenamedLatest','processingOlder','corpFirefox','missingManifest','assessmentError','delayed','wrongVersion','unavailable','failedPublication'
    foreach ($case in ($faults + $blocked + $prior + $other + @('processingPublished','assign','inPlace','publishedPair','legacy','healthy','delete','secondFailure','onlyOlder','onlyOlderInPlace'))) {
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
                    Check ($log.Contains('Kept entry new1 for Fixture (version 2). Intune may already have accepted the file.') -and
                        $log -match 'Assignments were not moved.*publishes later.*manually in Intune\. The next run will not move them\.') 'retention message'
                    if ($case -eq 'timeout') { Check (@($service.writes -match '/commit$').Count -eq 1) 'timed-out commit was resubmitted' }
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
        elseif ($case -eq 'delayed') {
            Check-Update (Invoke-Fixture $case) 'new1'
            Check ($service.publicationReads -eq 3) 'missing delayed read-back'
        }
        elseif ($case -in 'wrongVersion','unavailable','failedPublication') {
            $log = Invoke-Fixture $case
            Check ($log -match 'Publication unresolved' -and $log -match 'Failed uploads: Fixture' -and
                $service.publicationReads -in 1,60 -and $service.apps.new1 -and
                !($service.writes -match 'DELETE|/assign') -and !$service.assignments.new1.Count -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments) 'unresolved publication moved assignments or deleted app'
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
            } elseif ($case -in 'renamed','sharedOlder') {
                Check-Blocked
                $service.version = '3'
                Check-Blocked
            } elseif ($case -eq 'older') {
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
        elseif ($case -eq 'missingManifest') {
            $service.catalog = [ordered]@{ missing = 'Unavailable'; malformed = 'Invalid'; incomplete = 'Incomplete'; blank = 'Blank' }
            $log = Invoke-Fixture
            Check (!$service.writes.Count -and $log -match 'Apps skipped during discovery:' -and
                $log -match 'Failed to fetch app info for Unavailable' -and $log -match 'Invalid URL format' -and
                $log -match 'Missing name or version in Incomplete' -and $log -match 'Missing name or version in Blank' -and
                $log -notmatch 'No updates available|All operations completed successfully') 'missing manifest summary'
            Add-SecondApp
            $log = Invoke-Fixture
            Check ($log -match 'Successfully processed Second' -and $log -match 'Apps skipped during discovery:' -and
                $log -match 'Failed to fetch app info for Unavailable' -and
                $log -notmatch 'All operations completed successfully') 'partial catalog summary'
        }
        elseif ($case -eq 'assessmentError') {
            $service.failAssessment = 'Fixture'
            Add-SecondApp
            $log = Invoke-Fixture
            Check ($log -match 'Apps skipped during discovery:' -and $log -match 'Error fetching Intune app info for .Fixture.' -and
                $log -notmatch 'All operations completed successfully') 'discovery error summary'
            Check (($service.reads -join ',') -eq 'Fixture,Second') 'manifest read order'
            Check ($log -match 'Successfully processed Second' -and 'Second' -in $service.files.Values.source) 'other update'
            Check ((Get-Snapshot $service.apps.old) -ceq $old -and (Get-Snapshot $service.assignments.old) -ceq $assignments -and
                !($service.writes -match ' /old/') -and $service.files.Count -eq 1 -and $service.created -eq 1) 'unexpected change'
            Check ($log -notmatch 'NOT updated' -and 'Fixture' -in $service.assessed) 'candidate handling'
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
        elseif ($case -like 'pair*') {
            foreach ($reverse in $false,$true) {
                $service = New-Service
                $service.reverse = $reverse
                $service.inPlace = $case -like 'pairInPlace*'
                $service.noCopy = $case -like 'pairNoCopy*'
                $service.catalog = [ordered]@{ esr = 'Mozilla Firefox ESR' }
                $service.version = '153.9.0'
                $service.apps.old.displayName = 'Mozilla Firefox ESR'
                $service.apps.old.primaryBundleVersion = '152'
                $service.apps.extra = $service.apps.old.Clone()
                $service.apps.extra.id = 'extra'
                $service.apps.extra.primaryBundleVersion = '153'
                $service.assignments.extra = @()
                if ($case -eq 'pairMultiple') { $service.assignments.extra = @(@{ id='other-ring' }) }
                if ($case -notlike '*Unknown' -and $case -ne 'pairReadError') {
                    # Stale flags can mask a second ring or point at the wrong copy.
                    $service.apps.old.isAssigned = $case -ne 'pair'
                    $service.apps.extra.isAssigned = $case -in 'pair','pairNoCopy','pairInPlace'
                }
                if ($case -in 'pairInPlaceTie','pairInPlaceUnordered') {
                    $service.apps.old.primaryBundleVersion = if ($case -eq 'pairInPlaceTie') { '153.0' } else { 'unknown' }
                }
                if ($case -eq 'pairRenamedLatest') { $service.apps.extra.displayName = 'Corporate ESR' }
                if ($case -in 'pairRenamed','pairDraft','pairOlderDraft') { $service.apps.old.displayName = 'Corporate ESR' }
                if ($case -in 'pairDraft','pairOlderDraft') {
                    $service.apps.draft = $service.apps.extra.Clone()
                    $service.apps.draft.id = 'draft'
                    $service.apps.draft.publishingState = 'processing'
                    $service.apps.draft.primaryBundleVersion = if ($case -eq 'pairDraft') { $service.version } else { '151' }
                }
                $log = if ($case -in 'pairReadError','pairNoCopyUnknown','pairInPlaceUnknown') { Invoke-Fixture 'sourceRead' } else { Invoke-Fixture }
                if ($case -in 'pairMultiple','pairReadError','pairDraft','pairInPlaceTie','pairInPlaceUnordered') {
                    Check (!$service.writes.Count -and $log -match 'Mozilla Firefox ESR is NOT updated') 'ambiguous source or unresolved draft dispatched'
                } elseif ($case -in 'pairRenamed','pairOlderDraft') {
                    Check ($service.compared -eq '153' -and $service.files.cv1.app -eq 'new1' -and
                        $service.assignments.old.Count -eq 2 -and !$service.assignments.new1.Count -and
                        !($service.writes -match '/assign')) 'renamed assignment source used'
                } elseif ($service.noCopy) {
                    Check ($service.files.cv1.app -eq 'new1' -and !$service.hit -and
                        $service.assignments.old.Count -eq 2 -and !($service.writes -match '/assign')) 'no-copy publication'
                } elseif ($service.inPlace) {
                    Check (!$service.hit -and !$service.created -and $service.files.cv1.app -eq 'extra' -and
                        $service.assignments.old.Count -eq 2 -and !($service.writes -match '/assign')) 'wrong in-place destination'
                } else {
                    $expectedVersion = if ($case -eq 'pairRenamedLatest') { '152' } else { '153' }
                    Check ($service.compared -eq $expectedVersion -and
                        $service.assignments.new1.Count -eq 2 -and !$service.assignments.old.Count -and
                        !$service.assignments.extra.Count -and 'POST /new1/assign' -in $service.writes -and
                        'DELETE /old/assignments/a' -in $service.writes) 'wrong comparison or assignment transfer'
                }
            }
        }
        elseif ($case -eq 'corpFirefox') {
            $service.catalog = [ordered]@{ mozilla_firefox = 'Mozilla Firefox' }
            $service.apps.old.displayName = 'Corp Firefox'
            $log = Invoke-Fixture
            Check ($log -match 'Successfully processed Mozilla Firefox' -and $service.files.cv1.source -eq 'Mozilla Firefox' -and
                $service.assignments.new1.Count -eq 2 -and !$service.assignments.old.Count) 'renamed Firefox'
        }
        elseif ($case -in 'onlyOlder','onlyOlderInPlace') {
            $service.inPlace = $case -eq 'onlyOlderInPlace'
            $service.apps.old.publishingState = 'notPublished'
            $old = Get-Snapshot $service.apps.old
            $log = Invoke-Fixture
            Check (!$service.writes.Count -and (Get-Snapshot $service.apps.old) -ceq $old -and
                (Get-Snapshot $service.assignments.old) -ceq $assignments) 'draft-only inventory changed'
            Check-Report $log $false @('old')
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
            if ($case -eq 'legacy') {
                $service.apps.extra.Remove('publishingState')
                $log = Invoke-Fixture
                Check (!$service.writes.Count -and $log -match 'Fixture is NOT updated') 'unknown publication state'
            } else {
                Check-Skip
                Check-Skip
            }
        }
        Write-Host "$case | $($history -join ' -> ') | $($issues -join ', ')"
        if ($issues.Count) { $failures += $case }
    }
    Write-Host "Scenarios failed: $($failures.Count)"
    if ($failures.Count) { throw "Runbook failed-entry regression: $($failures -join ', ')" }
}
finally { $shell.Dispose(); Remove-Item -LiteralPath $root -Force -Recurse }

function Test-Selection {
    . ([scriptblock]::Create($functions -join "`n"))
    function Write-Log { param($Message, $Type) if ($Type -eq 'Error') { throw $Message } }
    function Is-ValidUrl { $true }
    function Get-GitHubAppInfo { @{ name = $args[0]; version = '2'; bundleId = $ids[$args[0]] } }
    function Get-AllMacOsApps { $tenantEntries }
    function Get-RunbookCveAssessment { param($JsonUrl, $CurrentVersion) $assessed[$JsonUrl] = $CurrentVersion }
    function Invoke-MgGraphRequest {
        param($Uri, $Method)
        if ($Method -ne 'Get') { throw 'Unexpected write' }
        @{ value = @($tenantEntries.Where({ $_.displayName -eq $appName })) }
    }

    $records = foreach ($name in 'A','B','Custom') {
        foreach ($id in 'a','b','other') {
            foreach ($state in 'published','notPublished','processing') {
                foreach ($version in '1','2','3') {
                    @{ isAssigned = $false; displayName = $name; primaryBundleId = $id; publishingState = $state; primaryBundleVersion = $version }
                }
            }
        }
    }
    $count = 0
    foreach ($second in 'a','b') {
        $ids = @{ A = 'a'; B = $second }
        foreach ($githubJsonUrls in @('A','B'),@('B','A')) {
            foreach ($UseExistingIntuneApp in $false,$true) {
                for ($i = 0; $i -lt $records.Count; $i++) {
                    for ($j = -1; $j -lt $records.Count; $j++) {
                        # Always include two separate entries with identical custom names and versions.
                        if ($j -ge 0 -and ($i * 83 + $j) % 97 -and
                            !($i -eq $j -and $records[$i].displayName -eq 'Custom')) { continue }
                        $tenantEntries = @($records[$i].Clone())
                        $tenantEntries[0].id = 'first'
                        if ($j -ge 0) { $tenantEntries += $records[$j].Clone(); $tenantEntries[1].id = 'last' }
                        $script:unpublishedWarnings = @()
                        $assessed = @{}
                        $actual = @(Get-IntuneApps 3>$null)
                        foreach ($app in $githubJsonUrls) {
                            $named = $tenantEntries.Where({ $_.displayName -eq $app })
                            $otherMatches = $tenantEntries.Where({ $_.primaryBundleId -eq $ids[$app] -and $_.displayName -ne $app })
                            $custom = $otherMatches.Where({ $_.displayName -eq 'Custom' })
                            $published = $named.Where({ $_.publishingState -eq 'published' -and $_.primaryBundleId -eq $ids[$app] })
                            $hold = $named.Count -and !$published.Count
                            $pool = @($published)
                            if (!$named.Count) {
                                if ($second -eq 'a') {
                                    $hold = $custom.Count
                                } else {
                                    $hold = $custom.Count -gt 1 -or
                                        $otherMatches.Count -gt $custom.Count -or
                                        $custom.Where({ $_.publishingState -ne 'published' }).Count
                                    $pool += @($custom)
                                }
                            }
                            if (!$pool.Where({ $_.primaryBundleVersion -ge '2' }).Count -and
                                $named.Where({ $_.publishingState -ne 'published' -and $_.primaryBundleVersion -ge '2' }).Count) { $hold = $true }
                            if ($UseExistingIntuneApp -and $pool.Count -gt 1 -and
                                $pool[0].primaryBundleVersion -eq $pool[1].primaryBundleVersion) { $hold = $true }
                            $result = $actual.Where({ $_.Name -eq $app })
                            $conflict = $named.Count -and !$published.Count -and
                                !$named.Where({ $_.publishingState -ne 'published' }).Count
                            $warning = [bool]($script:unpublishedWarnings -match "^$app is NOT updated")
                            if (($app -in $script:changedBundleApps) -ne $conflict -or $warning -ne ($hold -and !$conflict)) {
                                throw "Wrong warning list for $i/$j, $app, B=$second, in-place=$UseExistingIntuneApp"
                            }
                            $expected = Select-LatestAppRecord $pool
                            $current = if (!$hold -and $expected.primaryBundleVersion -eq '1') { "1" } else { $null }
                            if ($result.Count -ne [int](!$hold) -or
                                $assessed[$app] -ne $current -or (!$hold -and (
                                    $result[0].IntuneAppId -or [string]$result[0].LatestAppId -ne [string]$expected.id -or
                                    $result[0].IntuneVersion -ne $(if ($expected) { $expected.primaryBundleVersion } else { 'Not in Intune' })
                                ))) { throw "Selection $i/$j, $app, B=$second, in-place=$UseExistingIntuneApp" }
                        }
                        $count++
                    }
                }
            }
        }
    }
    Write-Host "Selection combinations: $count"
}
Test-Selection
