$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$order = "If you decided to remove assignments from one of these versions, read the README section 'Two versions of an app are assigned' first. Remove its included groups, all users and all devices before its excluded groups, and only after you checked that nobody who should have the app loses it."
if (!(@(Get-Content (Join-Path $root 'README.md')) -cmatch '^#+ Two versions of an app are assigned$')) {
    throw "README.md has no heading 'Two versions of an app are assigned', but the warning about several assigned versions names it."
}
$work = New-Item -ItemType Directory (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid()))
$timer = [Diagnostics.Stopwatch]::StartNew()
$base = 'https://graph.microsoft.com/beta/deviceAppManagement/mobileApps'
$group = '99999999-9999-9999-9999-999999999999'
$filter = '88888888-8888-8888-8888-888888888888'
$ids = @('')
foreach ($n in 1..7) { $ids += "$n"*8 + '-' + "$n"*4 + '-' + "$n"*4 + '-' + "$n"*4 + '-' + "$n"*12 }

# Keep both complete entry points, their paged reads, selection, move and exit paths.
# Replace external dependencies, including the direct .NET installer fallback.
function New-FixtureScript($file) {
    $source = [IO.File]::ReadAllText((Join-Path $root $file))
    $ast = [Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null)
    $external = 'EncryptFile','Get-AppFile','Download-AppFile','Get-DownloadedAppFile','Add-IntuneAppLogo',
        'UploadFileToAzureStorage','Wait-IntuneUpload','Get-AppCveInfo','Get-RunbookCveAssessment',
        'Invoke-CveDataRequest','Clear-MemoryAggressively','Get-GitHubAppInfo','Show-FilePickerDialog'
    foreach ($fn in ($ast.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in $external
    } | Sort-Object { -$_.Extent.StartOffset })) {
        $source = $source.Remove($fn.Extent.StartOffset, $fn.Extent.Text.Length)
    }
    if ($source -match 'WebClient|WebRequest\]::|HttpClient\]|\.GetAsync\(|TcpClient|Dns\]|Client\.OpenRead') {
        throw "Unmocked transport in $file"
    }
    $source = $source -replace '(?m)^\s*\[System\.GC\]::(Collect|WaitForPendingFinalizers)\(\)\s*$',''
    if ($file -eq 'IntuneBrew.ps1') {
        $warning = $ast.EndBlock.Statements | Where-Object Name -eq Get-AssignedVersionWarning
        $parameters = $warning.Body.ParamBlock.Extent.Text
        $source = $source.Replace($parameters, $parameters + '; if ($case -eq "clockThrow") { throw "Warning failed" }')
        $scanApp = '$intuneAppVersions = Get-IntuneApp'
        $source = $source.Replace($scanApp, 'if ($sim.clock) { $intuneAppVersions = Get-IntuneApp -CatalogTimer $sim.clock } else { ' + $scanApp + ' }; $sim.afterScan = $ErrorActionPreference')
    }
    $scan = '$intuneAppVersions = Get-IntuneApps'
    $source = $source.Replace($scan, $scan + '
$sim.afterScan = $ErrorActionPreference
$sim.returned = @($intuneAppVersions)
$sim.queued = $script:assignedVersionWarnings')
    $path = Join-Path $work $file
    [IO.File]::WriteAllText($path,$source)
    return $path
}
function Import-Module {}
function Connect-MgGraph {}
function Disconnect-MgGraph {}
function Get-MgContext { @{ TenantId=$group; Scopes=@('DeviceManagementApps.ReadWrite.All','Group.Read.All','GroupMember.Read.All','Directory.Read.All') + @($requiredPermissions) } }
function Get-AutomationVariable {
    [CmdletBinding()]param($Name)
    switch ($Name) {
        AuthenticationMethod { 'SystemManagedIdentity' }
        CopyAssignments { $mode -ne 'off' }
        UseExistingIntuneApp { $mode -eq 'existing' }
        MaxAppsPerRun { 10 }
    }
}
function Start-Sleep { param($Seconds,$Milliseconds) $sim.calls.Add("sleep $Seconds/$Milliseconds") }
function Get-PSDrive { @{Free=2GB} }
function Show-FilePickerDialog { throw 'Unexpected file picker' }
function Read-Host {
    param($Prompt)
    $answer = $sim.answers.Dequeue()
    if ($Prompt -like '*copy the listed existing assignments*') { $sim.copyAnswer=$answer }
    $answer
}
function Invoke-RestMethod {
    $result = [ordered]@{}
    foreach ($key in $sim.catalog.Keys) { $result[$key]="https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps/$key.json" }
    [pscustomobject]$result
}
function Invoke-WebRequest { @{Headers=@{'Content-Length'=1}} }
function Get-GitHubAppInfo {
    $name = [regex]::Match("$args",'Apps/([a-z]+)\.json').Groups[1].Value
    if ($sim.clock) {
        $sim.manifests.Add($name)
        if ($name -eq 'bravo' -and $sim.slowManifest) { $sim.clock.Advance() }
    }
    $sim.catalog[$name].Clone()
}
function Get-AppCveInfo { @{vulnerabilities=@()} }
function Get-RunbookCveAssessment { @{Held=$false} }
function Get-AppFile { Set-Content ./fixture.pkg 'x'; Join-Path $PWD 'fixture.pkg' }
function Download-AppFile {
    $file = Join-Path $args[3] 'fixture.pkg'
    $appFiles[$file]=$true
    Set-Content $file 'x'
    $file
}
function EncryptFile {
    if ($appFiles) { $appFiles["$($args[0]).bin"]=$true }
    Set-Content "$($args[0]).bin" 'x'
    @{}
}
function Wait-IntuneUpload { if ($args[1] -eq 'Commit') { @{uploadState='commitFileSuccess'} } }
function UploadFileToAzureStorage {}
function Add-IntuneAppLogo {}
function Clear-MemoryAggressively {}

function New-Assignment {
    @{ id=$ids[5]; intent='required'; settings=@{notifications='showAll'}
       target=@{'@odata.type'='#microsoft.graph.groupAssignmentTarget'; groupId=$group
           deviceAndAppManagementAssignmentFilterType='include'; deviceAndAppManagementAssignmentFilterId=$filter} }
}
function Add-Version($index,$version,$rows,$name='alpha') {
    $id = $ids[$index]
    $sim.apps.Add(@{id=$id; displayName=$name; primaryBundleId="test.$name"; primaryBundleVersion=$version; publishingState='published'})
    $sim.lists[$id] = @($rows)
    $sim.catalog[$name] = @{name=$name;bundleId="test.$name";version=$version;fileName="$name.pkg";url='https://example.invalid/app.pkg'}
}
function Invoke-MgGraphRequest {
    [CmdletBinding()]param($Method='GET',[Parameter(Position=0)]$Uri,$Body,$ContentType)
    $sim.calls.Add("$Method $Uri")
    if ($Uri -like 'https://graph.microsoft.com/v1.0/groups/*') { return @{displayName='Staff'} }
    if ($Uri.StartsWith("${base}?")) {
        $inventoryPage = @{value=@(foreach ($app in $sim.apps) {
            $copy = $app.Clone()
            $copy.isAssigned = $sim.lists[$app.id].Count -gt 0
            if ($sim.marks.ContainsKey($app.id)) { $copy.isAssigned=$sim.marks[$app.id] }
            if ($copy.isAssigned -is [string] -and $copy.isAssigned -eq 'missing') { $copy.Remove('isAssigned') }
            if ($case -eq 'missingId' -and $app.id -eq $ids[1]) { $copy.Remove('id') }
            $copy
        })}
        if ($case -like 'overlap*') {
            if ($Uri -eq "${base}?page=2") {
                $inventoryPage.value = @($inventoryPage.value[-1])
                if ($case -eq 'overlapCase') { $inventoryPage.value[0].id = $inventoryPage.value[0].id.ToUpperInvariant() }
            }
            else { $inventoryPage.'@odata.nextLink' = "${base}?page=2" }
        }
        return $inventoryPage
    }
    if ($Method -eq 'POST' -and $Uri -eq $base) {
        $bodyObject = ConvertFrom-Json $Body
        $index = [int]$bodyObject.primaryBundleVersion.Split('.')[0]
        Add-Version $index $bodyObject.primaryBundleVersion @() $bodyObject.displayName
        return @{id=$ids[$index]}
    }
    if ($Method -eq 'POST' -and $Uri -match '/(contentVersions|files|commit)$') { return @{id='1'} }
    if ($Method -eq 'PATCH') { $sim.uploaded=$true; return }
    if ($Uri -notmatch '/mobileApps/([^/]+)/(assign|assignments)(?:/([^?]+))?(\?.+)?$') { throw "Unexpected request $Method $Uri" }
    $id,$item,$page = $Matches[1],$Matches[3],$Matches[4]
    if ($Method -eq 'POST') {
        if ($case -eq 'refused') { throw 'HTTP 400' }
        $sim.lists[$id] = @((ConvertFrom-Json $Body -AsHashtable).mobileAppAssignments)
        $sim.lists[$id][0].id = $ids[6]
        return
    }
    if ($Method -eq 'DELETE') { $sim.lists[$id]=@($sim.lists[$id] | Where-Object id -ne $item); return }
    if ($item) { return $sim.lists[$id] | Where-Object id -eq $item }
    if ($case -eq 'outage' -and $sim.uploaded -and ($id -eq $ids[2] -or ++$sim.oldReads -eq 1)) {
        throw [Net.Http.HttpRequestException]::new('HTTP 503',$null,[Net.HttpStatusCode]::ServiceUnavailable)
    }
    if ($case -eq 'second' -and $id -eq $ids[2]) { throw 'HTTP 403' }
    if ($id -eq $ids[1]) {
        if ($sim.clock) {
            $sim.clock.Advance()
            if ($case -like 'clockTimeout*') { throw [TimeoutException]::new('Private') }
        }
        switch ($case) {
            timeout { throw [TimeoutException]::new("Private $group user@example.invalid") }
            empty { return $null }
            invalid { return @{value='invalid'} }
            page {
                if ($page) { throw 'HTTP 503' }
                return @{value=$sim.lists[$id]; '@odata.nextLink'="${Uri}?page=2"}
            }
            { $_ -match '^\d{3}$' } { throw "HTTP $case Private $group user@example.invalid" }
        }
    }
    return @{value=$sim.lists[$id]}
}

function Get-ExpectedLine($versions,$name='alpha') {
    $line = "${name}: $($versions.Count) versions are assigned in Intune: $($versions -join ', '). An earlier move of assignments may be unfinished, or they may be assigned separately on purpose. Compare their assignments in Intune first, then check which version each group should get, and which groups must stay excluded. $order"
    if ($runbook) { $line += ' While more than one version is assigned, the Runbook does not update this app.' }
    elseif ($mode -notin 'off','existing','interactive') { $line += ' Until only one version is assigned, new versions do not get assignments.' }
    $line
}
function Test-Run($case,$mode,$expected,$requests) {
    $sim.calls = [Collections.Generic.List[string]]::new()
    $sim.answers = [Collections.Queue]::new([object[]]@('all','y','n','n'))
    if ($case -eq 'acceptCopy') { $sim.answers = [Collections.Queue]::new([object[]]@('all','y','y','n','n')) }
    $sim.uploaded = $false
    $sim.returned = $null
    $options = @{}
    if (!$runbook) {
        $options.ConfigFile = './fixture.json'
        if ($mode -notin 'interactive','interactiveCopy') {
            $options.NonInteractive = $true
            if ($mode -eq 'upload') { $options.Upload='alpha' } else { $options.UpdateAll=$true }
        }
        if ($mode -eq 'preserve') { $options.PreserveAssignments=$true }
        elseif ($mode -notin 'off','interactive') { $options.CopyAssignments=$true }
        if ($mode -eq 'existing') { $options.UseExistingIntuneApp=$true }
        if ($mode -eq 'dry') { $options.DryRun=$true }
    }
    $global:LASTEXITCODE=0
    if ($case -eq 'preference') { $ErrorActionPreference = 'Continue'; $sim.afterScan = $null }
    $output = @(& $path @options *>&1)
    $rc = $LASTEXITCODE
    if ($case -eq 'preference' -and $sim.afterScan -ne 'Continue') { throw "$file leaked the warning preference" }
    $lines = @(foreach ($record in $output) {
        if ($runbook -and $record -is [string] -and $record -match '^\[.+?\] \[Warning\] (.+: \d+ versions are .+)$') { $Matches[1] }
        elseif (!$runbook -and $record -is [Management.Automation.WarningRecord] -and $record.Message -match ': \d+ versions are ') { $record.Message }
    })
    $text = $output -join "`n"
    if ($runbook -and ($null -in $sim.queued -or ($output -match '^\[.+?\] \[Warning\]\s*$'))) {
        throw "$case $mode queued or printed an empty warning"
    }
    foreach ($line in $lines) {
        $count = [regex]::Matches($line, [regex]::Escape($order)).Count
        if ($count -ne [int]($line -match ': \d+ versions are assigned in Intune')) { throw "$file $case $mode gave the removal order $count times: $line" }
        if ($line.Replace($order, '') -match '\b(remove|clean up|delete)\b') { throw "$file $case gave removal advice" }
    }
    if ($rc -ne [int]($case -eq 'clockThrow') -or ($lines -join "`n") -cne ($expected -join "`n") -or
        ($sim.calls -join "`n") -cne (@($inventory) + $requests -join "`n") -or $text -match 'Private|user@example.invalid' -or
        ($runbook -and ($sim.returned -match ': \d+ versions are '))) {
        throw "$file $case $mode exit $rc`nExpected $expected`n$requests`nActual $($sim.calls -join ' ')`n$text"
    }
    if ($case -in 'outage','refused' -and $text -cnotlike '*Completed with assignment warnings for alpha. Set missing assignments manually in Intune. The next run will not retry for versions that are already current.*') {
        throw "$file $case lost the move warning"
    }
    if ($case -eq 'refused' -and !$text.Contains("Lists as read now. Old version 1.0 (ID $($ids[1])): required: group ID $group filter include $filter. New version $index.0 (ID $($ids[$index])): empty.")) {
        throw "$file used the wrong assignment source: $text"
    }
    if ($case -in 'same','staleOne','staleNone' -and !$runbook -and
        $text -cnotlike '*alpha has multiple assigned copies. Assignments will be left unchanged.*') { throw 'Missing original warning' }
    if ($case -eq 'later' -and $runbook -and
        $text -cnotlike '*alpha is NOT updated. Multiple published copies have assignments. Check assignments in Intune.*') { throw 'Missing skipped update' }
    if ($case -eq 'clockThrow' -and $text -notmatch 'Warning failed') { throw 'Expected warning failure' }
    if ($sim.clock) {
        if (($text -match '15 minutes') -ne $sim.limit -or ($sim.manifests -join ',') -ne $sim.scanned -or
            $sim.clock.IsRunning -ne ($case -ne 'clockStopped')) {
            throw "$case $mode clock or discovery changed: $($sim.manifests) $text"
        }
    }
    $script:runs++
}
function New-Simulation {
    @{apps=[Collections.Generic.List[object]]::new();lists=@{};marks=@{};catalog=[ordered]@{};oldReads=0}
}
function Get-UploadRequests($index) {
    $app = "$base/$($ids[$index])"
    $content = "$app/microsoft.graph.macOSPkgApp/contentVersions"
    "POST $base"; "POST $content"; "POST $content/1/files"; "POST $content/1/files/1/commit"; "PATCH $app"
}
$runs=0
Push-Location $work
try {
    @{tenantId=$group;appId=$group;certificateThumbprint='1'*40} | ConvertTo-Json | Set-Content fixture.json
    foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
        $runbook = $file -like '*Runbook*'
        $path = New-FixtureScript $file
        $query = "(isof('microsoft.graph.macOSDmgApp') or isof('microsoft.graph.macOSPkgApp'))"
        if (!$runbook) { $query = [Uri]::EscapeDataString($query) }
        $inventory = "Get ${base}?`$filter=$query"
        $read = @($ids | ForEach-Object { "Get $base/$_/assignments" })
        $pair = @($read[1],$read[2])
        $v1,$v2,$v3 = 1..3 | ForEach-Object { "$_.0 (ID $($ids[$_]))" }
        $mode = 'copy'
        foreach ($case in 'one','missing','string','missingId','same','different','extra','gap','emptyNewest','three',
            'noVersion','uncomparable','sameVersion','tiedNewest','tiedOlder','orderMismatch',
            'overlap','overlapCase','overlapUpdate','overlapPair',
            'staleOne','staleNone','503','403','timeout','empty','invalid','page','second','multi') {
            $sim = New-Simulation
            $old = New-Assignment
            $new = New-Assignment
            $new.id = $ids[6]
            $excluded = @{id=$ids[7];intent='required';target=@{'@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget';groupId=$ids[4]}}
            Add-Version 1 '1.0' $old
            Add-Version 2 '2.0' $new
            $requests = $pair
            $expected = Get-ExpectedLine @($v2,$v1)
            switch ($case) {
                one {
                    $sim.lists[$ids[1]]=@()
                    Add-Version 3 '3.0' @()
                    Add-Version 4 '4.0' @()
                    $expected=$requests=@()
                }
                { $_ -in 'missing','string' } {
                    $sim.marks[$ids[1]] = if ($case -eq 'missing') { 'missing' } else { 'true' }
                    $expected=$requests=@()
                }
                missingId { $expected=$requests=@() }
                { $_ -like 'overlap*' } {
                    $requests=@("Get ${base}?page=2")
                    if ($case -eq 'overlapPair') {
                        $requests += $pair
                    }
                    else {
                        $sim.apps.RemoveAt(0)
                        $expected=@()
                        if ($case -eq 'overlapCase') {
                            $sim.apps[0].id='aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
                            $sim.lists[$sim.apps[0].id]=@($new)
                        }
                        if ($case -eq 'overlapUpdate') {
                            $sim.catalog.alpha.version='3.0'
                            # Main already checks both occurrences when resolving a source.
                            $requests += $read[2],$read[2]
                            if (!$runbook) { $requests += Get-UploadRequests 3 }
                        }
                    }
                }
                different { $old.target.groupId=$ids[3] }
                extra { $sim.lists[$ids[1]] += $excluded }
                gap {
                    $sim.lists[$ids[2]]=@()
                    Add-Version 3 '3.0' $new
                    $requests=@($read[1],$read[3])
                    $expected=Get-ExpectedLine @($v3,$v1)
                }
                emptyNewest { Add-Version 3 '3.0' @() }
                three {
                    Add-Version 3 '3.0' $new
                    $requests += $read[3]
                    $expected=Get-ExpectedLine @($v3,$v2,$v1)
                }
                noVersion {
                    $sim.apps[0].Remove('primaryBundleVersion')
                    $expected=Get-ExpectedLine @($v2,"unknown version (ID $($ids[1]))")
                }
                uncomparable {
                    $sim.apps[0].primaryBundleVersion='unknown'
                    $sim.apps[1].primaryBundleVersion='latest'
                    Add-Version 3 '3.0' @()
                    $expected=Get-ExpectedLine @("unknown (ID $($ids[1]))","latest (ID $($ids[2]))")
                }
                sameVersion {
                    $sim.apps[0].primaryBundleVersion='2.0'
                    $expected=Get-ExpectedLine @("2.0 (ID $($ids[1]))",$v2)
                }
                tiedNewest {
                    Add-Version 3 '2.0' $new
                    $requests += $read[3]
                    $expected=Get-ExpectedLine @($v2,"2.0 (ID $($ids[3]))",$v1)
                }
                tiedOlder {
                    $sim.apps[1].primaryBundleVersion='1.0'
                    Add-Version 3 '2.0' $new
                    $requests += $read[3]
                    $expected=Get-ExpectedLine @("2.0 (ID $($ids[3]))",$v1,"1.0 (ID $($ids[2]))")
                }
                orderMismatch {
                    # Preserve the display order for long version components.
                    $sim.apps[0].primaryBundleVersion='1.999999999999'
                    $sim.apps[1].primaryBundleVersion='1.1000000000000'
                    $sim.catalog.alpha.version='1.999999999999'
                    $expected=Get-ExpectedLine @("1.999999999999 (ID $($ids[1]))","1.1000000000000 (ID $($ids[2]))")
                }
                { $_ -in 'staleOne','staleNone' } {
                    $sim.lists[$ids[1]]=@()
                    if ($case -eq 'staleNone') { $sim.lists[$ids[2]]=@() }
                    $sim.marks[$ids[1]]=$sim.marks[$ids[2]]=$true
                    $expected=@()
                }
                { $_ -in '503','403','timeout','empty','invalid','page' } {
                    $requests=@($read[1])
                    if ($case -eq 'page') { $requests += "$($read[1])?page=2" }
                    $cause=@{'503'='HTTP 503';'403'='HTTP 403';timeout='TimeoutException';empty='RuntimeException';invalid='RuntimeException';page='HTTP 503'}[$case]
                    $expected="alpha: 2 versions are marked as assigned in Intune, but their assignments could not be read. $cause."
                }
                second {
                    Add-Version 3 '3.0' $new
                    $expected='alpha: 3 versions are marked as assigned in Intune, but their assignments could not be read. HTTP 403.'
                }
                multi {
                    Add-Version 3 '1.0' $old bravo
                    Add-Version 4 '1.0' $old charlie
                    Add-Version 5 '2.0' $new charlie
                    $requests += $read[4],$read[5]
                    $expected=@((Get-ExpectedLine @($v2,$v1)),
                        (Get-ExpectedLine @("2.0 (ID $($ids[5]))","1.0 (ID $($ids[4]))") charlie))
                }
            }
            Test-Run $case $mode $expected $requests
            if ($case -eq 'same') { Test-Run $case $mode $expected $requests }
        }

        $sim = New-Simulation
        Add-Version 1 '1.0' (New-Assignment)
        Add-Version 2 '2.0' (New-Assignment)
        $mode = if ($runbook) { 'copy' } else { 'interactiveCopy' }
        Test-Run preference $mode (Get-ExpectedLine @($v2,$v1)) $pair

        # A non-stable peer keeps the full scan on the legacy tie-breaker.
        # Sorting only the two assigned entries would put stable.2 first.
        $sim = New-Simulation
        Add-Version 1 '1.0.0-stable.1' (New-Assignment)
        Add-Version 2 '1.0.0-stable.2' (New-Assignment)
        Add-Version 3 '1.0.0-beta' @()
        $sim.catalog.alpha.version='1.0.0-stable.1'
        $mode = 'copy'
        Test-Run latest $mode (Get-ExpectedLine @("1.0.0-stable.1 (ID $($ids[1]))","1.0.0-stable.2 (ID $($ids[2]))")) $pair

        # A current scan and the next release for each selection/copy mode.
        $modes = @('copy','off','existing')
        if (!$runbook) { $modes += 'preserve','dry','upload','interactive','interactiveCopy' }
        foreach ($mode in $modes) {
            $sim = New-Simulation
            Add-Version 1 '1.0' (New-Assignment)
            Add-Version 2 '2.0' (New-Assignment)
            $expected = Get-ExpectedLine @($v2,$v1)
            $requests = $pair
            if ($runbook -and $mode -ne 'copy') { $requests=$expected=@() }
            Test-Run current $mode $expected $requests
            $sim.catalog.alpha.version='3.0'
            if (!$runbook -and $mode -ne 'dry') {
                if ($mode -eq 'existing') { $requests += @(Get-UploadRequests 2)[1..4] }
                else { $requests += Get-UploadRequests 3 }
            }
            if ($runbook -and $mode -ne 'copy') {
                $requests = @('sleep 10/')
                if ($mode -eq 'existing') { $requests += @(Get-UploadRequests 2)[1..4] }
                else { $requests += Get-UploadRequests 3 }
                $requests += 'sleep 2/'
            }
            Test-Run update $mode $expected $requests
            if ($sim.lists[$ids[3]].Count) { throw "$file $mode copied from an ambiguous source" }
        }

        $mode = 'copy'
        $before = @()
        $after = @()
        if ($runbook) { $before=@('sleep 10/'); $after=@('sleep 2/') }
        $lookup = "GET https://graph.microsoft.com/v1.0/groups/${group}?`$select=displayName"
        $sim = New-Simulation
        Add-Version 1 '1.0' (New-Assignment)
        $sim.catalog.alpha.version='2.0'
        $publish = $before + $read[1] + $lookup + @(Get-UploadRequests 2)
        $retry = @('sleep 2/',$read[2])
        Test-Run outage copy @() ($publish + $read[1] + 'sleep 2/' + $read[1] + "POST $base/$($ids[2])/assign" + $read[2] + $retry*3 + $read[1] + $read[2] + $after)
        $simulatedCopy = $sim.lists[$ids[2]]
        $expected = Get-ExpectedLine @($v2,$v1)
        Test-Run rerun copy $expected $pair
        foreach ($index in 3,4) {
            $sim.catalog.alpha.version="$index.0"
            $requests=$pair
            if (!$runbook) {
                if ($index -eq 4) { $requests += $read[3] }
                $requests += Get-UploadRequests $index
            }
            Test-Run later copy $expected $requests
        }

        # Continue from the 4.0 run, keeping any empty publications.
        $sim.lists[$ids[1]]=@()
        $sim.catalog.alpha.version='5.0'
        $requests=$pair
        if (!$runbook) { $requests += $read[3],$read[4] }
        $item = "$base/$($ids[2])/assignments/$($ids[6])"
        Test-Run afterLaterCleanup copy @() ($requests + $before + $read[2] + $lookup + @(Get-UploadRequests 5) + $read[2] +
            "POST $base/$($ids[5])/assign" + $read[5] + $read[5] + "GET $item" + "DELETE $item" + $read[2] + $after)
        if ($sim.lists[$ids[2]].Count -or $sim.lists[$ids[5]].Count -ne 1) { throw "$file failed to move from 2.0 to 5.0" }

        # Manual cleanup leaves the newest version as the only source.
        $sim = New-Simulation
        Add-Version 1 '1.0' @()
        Add-Version 2 '2.0' $simulatedCopy
        Test-Run cleaned copy @() @()
        $sim.catalog.alpha.version='3.0'
        $item = "$base/$($ids[2])/assignments/$($ids[6])"
        Test-Run move copy @() ($pair + $before + $read[2] + $lookup + @(Get-UploadRequests 3) + $read[2] +
            "POST $base/$($ids[3])/assign" + $read[3] + $read[3] + "GET $item" + "DELETE $item" + $read[2] + $after)
        if ($sim.lists[$ids[2]].Count -or $sim.lists[$ids[3]].Count -ne 1) { throw "$file failed to move after cleanup" }

        if (!$runbook) {
            # Bravo has a unique source, so the interactive copy prompt is reached.
            $sim = New-Simulation
            Add-Version 1 '1.0' (New-Assignment)
            Add-Version 2 '2.0' (New-Assignment)
            Add-Version 4 '4.0' (New-Assignment) bravo
            $sim.catalog.alpha.version='3.0'
            $sim.catalog.bravo.version='5.0'
            $mode = 'interactive'
            $expected = Get-ExpectedLine @($v2,$v1)
            $item = "$base/$($ids[4])/assignments/$($ids[5])"
            Test-Run acceptCopy interactive $expected ($pair + $read[4] + $lookup + @(Get-UploadRequests 3) +
                @(Get-UploadRequests 5) + $read[4] + "POST $base/$($ids[5])/assign" + $read[5] + $read[5] +
                "GET $item" + "DELETE $item" + $read[4])
            if ($sim.copyAnswer -ne 'y' -or $sim.lists[$ids[1]].Count -ne 1 -or $sim.lists[$ids[2]].Count -ne 1 -or
                $sim.lists[$ids[3]].Count -or $sim.lists[$ids[4]].Count -or $sim.lists[$ids[5]].Count -ne 1) {
                throw 'Unexpected assignment state after accepting the interactive copy prompt'
            }
        }

        $sim = New-Simulation
        Add-Version 1 '1.0' (New-Assignment)
        foreach ($index in 2..4) {
            $sim.catalog.alpha.version="$index.0"
            $requests = @()
            if ($index -gt 2) { $requests += $read[1..($index-1)] }
            Test-Run refused copy @() ($requests + $before + $read[1] + $lookup + @(Get-UploadRequests $index) +
                $read[1] + "POST $base/$($ids[$index])/assign" + $read[1] + $read[$index] + $after)
            if ($sim.lists[$ids[1]].Count -ne 1 -or $sim.lists[$ids[$index]].Count) { throw "$file refused assignment changed" }
        }

        if (!$runbook) {
            # Advance only a running clock, keeping both real 15-minute checks in the scan.
            foreach ($case in 'clockCopy','clockOff','clockTimeout','clockNoLine','clockResume','clockTimeoutResume','clockStopped','clockSource','clockThrow') {
                $sim = New-Simulation
                $sim.clock = [pscustomobject]@{ IsRunning=($case -ne 'clockStopped'); Elapsed=[TimeSpan]::Zero }
                $sim.clock | Add-Member ScriptMethod Stop { $this.IsRunning=$false }
                $sim.clock | Add-Member ScriptMethod Start { $this.IsRunning=$true }
                $sim.clock | Add-Member ScriptMethod Advance { if ($this.IsRunning) { $this.Elapsed += [TimeSpan]::FromMinutes(16) } }
                $sim.manifests = [Collections.Generic.List[string]]::new()
                $sim.slowManifest = $case -in 'clockNoLine','clockResume','clockTimeoutResume'
                $sim.limit = $sim.slowManifest -or $case -eq 'clockSource'
                $sim.scanned = 'alpha,bravo'
                $mode = if ($case -eq 'clockOff') { 'off' } else { 'copy' }
                Add-Version 1 '1.0' (New-Assignment)
                Add-Version 2 '2.0' (New-Assignment)
                Add-Version 4 '4.0' @() bravo
                $sim.catalog.bravo.version='5.0'
                $expected = Get-ExpectedLine @($v2,$v1)
                $requests = $pair
                if ($case -like 'clockTimeout*') {
                    $expected = 'alpha: 2 versions are marked as assigned in Intune, but their assignments could not be read. TimeoutException.'
                    $requests = @($read[1])
                }
                if ($case -eq 'clockNoLine') {
                    $sim.lists[$ids[1]] = @()
                    $expected = $requests = @()
                }
                if ($sim.slowManifest) { Add-Version 6 '6.0' @() charlie }
                if ($case -eq 'clockThrow') {
                    $mode = 'interactive'
                    $sim.catalog.bravo.version='4.0'
                    $expected = $requests = @()
                }
                elseif ($case -eq 'clockSource') {
                    # Main already reads both lists to choose a source. That time must count.
                    $sim.catalog.alpha.version='3.0'
                    $sim.scanned='alpha'
                    $requests += Get-UploadRequests 3
                }
                elseif ($mode -eq 'off') { $requests += Get-UploadRequests 5 }
                else { $requests += @($read[4]) + @(Get-UploadRequests 5) + $read[4] }
                Test-Run $case $mode $expected $requests
            }
        }
    }
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $work -Recurse -Force
}
Write-Host "$runs assigned version runs passed on $($PSVersionTable.PSVersion) in $($timer.Elapsed)."
