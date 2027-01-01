$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('exact-name-' + [guid]::NewGuid())
$null = New-Item -ItemType Directory -Path $root
Push-Location $root
try {
    # Keep selection, discovery, filtering, upload and summary in isolated script scopes.
    # Substitute authentication, external services and binary transfer.
    foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
        $source = Get-Content (Join-Path $PSScriptRoot "../$file") -Raw
        $ast = [Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null)
        $functions = foreach ($node in $ast.EndBlock.Statements) {
            if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -notin 'EncryptFile','Get-AppFile','Download-AppFile','Add-IntuneAppLogo',
                'UploadFileToAzureStorage','Wait-IntuneUpload','Get-AppCveInfo','Get-RunbookCveAssessment',
                'Clear-MemoryAggressively','Is-ValidUrl','Get-GitHubAppInfo') {
                $node.Extent.Text
            }
        }
        $main = $source.Substring($source.IndexOf('# Retrieve Intune app versions'))
        $main = $main -replace '(?m)^ +\[System.GC\]::(Collect|WaitForPendingFinalizers)\(\)', ''
        if ($file -eq 'IntuneBrew.ps1') {
            $start = $source.LastIndexOf('# Fetch supported apps from GitHub repository')
            $selection = $source.Substring($start,$source.IndexOf('function Read-BoundedCveContent')-$start)
            $localStart = $source.IndexOf('Test-LocalUploadArguments -Options $PSBoundParameters')
            $selection = $source.Substring($localStart,$source.IndexOf('Write-Host "',$localStart)-$localStart) + $selection
            $main = $ast.ParamBlock.Extent.Text + "`n" + ($functions -join "`n") + "`n" + $selection + $main
        }
        else { $main = ($functions -join "`n") + "`n" + $main }
        Set-Content (Join-Path $root $file) $main
    }

    $gitHubRespositoryRawUrl = 'https://raw.githubusercontent.com/ugurkocde/IntuneBrew'
    function Invoke-RestMethod { [pscustomobject]$urls }
    function Get-GitHubAppInfo {
        if ($args[0] -eq 'local-upload://selected') { return $script:ExplicitLocalAppInfo }
        $fixtures[[IO.Path]::GetFileNameWithoutExtension($args[0])]
    }
    function Is-ValidUrl { $true }
    function Start-Sleep {}
    function Disconnect-MgGraph {}
    function Clear-MemoryAggressively {}
    function Get-AppCveInfo { @{ vulnerabilities=@() } }
    function Get-RunbookCveAssessment { @{ Held=$false } }
    function Get-PSDrive { @{ Free=2GB } }
    function Invoke-WebRequest { @{ Headers=@{ 'Content-Length'=1 } } }
    function Read-Host { throw 'Unexpected prompt' }
    function Get-AppFile { Set-Content ./fixture.pkg 'fixture'; Join-Path $root 'fixture.pkg' }
    function Download-AppFile {
        $path = Join-Path $args[3] 'fixture.pkg'
        $appFiles[$path] = $true
        Set-Content $path 'fixture'
        $path
    }
    function EncryptFile {
        if ($appFiles) { $appFiles["$($args[0]).bin"] = $true }
        Set-Content "$($args[0]).bin" 'encrypted'
        @{}
    }
    function Wait-IntuneUpload { if ($args[1] -eq 'Commit') { @{ uploadState='commitFileSuccess' } } }
    function UploadFileToAzureStorage {}
    function Add-IntuneAppLogo {}
    function Invoke-MgGraphRequest {
        param($Method,$Uri,$Body)
        if ($Uri -like '*/groups/*') { return @{ displayName='Excluded' } }
        $route = "$Method " + ($Uri -replace '^.*/mobileApps','')
        $service.calls += $route
        switch -Regex ($route) {
            '^GET \?' {
                if ($Uri -match 'macOsVppApp') { return @{ value=@() } }
                return @{ value=@($service.apps.Values) }
            }
            '^POST $' {
                $id = 'new' + (++$service.created)
                $service.apps[$id] = $Body | ConvertFrom-Json -AsHashtable
                $service.apps[$id].id = $id
                $service.assignments[$id] = @()
                return @{ id=$id }
            }
            '^POST /[^/]+/.+/(contentVersions|files|commit)$' { return @{ id='content' } }
            '^PATCH /([^/]+)$' {
                $entry = $service.apps[$Matches[1]]
                $data = $Body | ConvertFrom-Json
                if ($data.displayName) { $entry.displayName = $data.displayName }
                $entry.primaryBundleVersion = $data.primaryBundleVersion
                $entry.primaryBundleId = $data.primaryBundleId
                $entry.publishingState = 'published'
                return
            }
            '^GET /([^/]+)/assignments$' { return @{ value=$service.assignments[$Matches[1]] } }
            '^GET /([^/]+)/assignments/(.+)$' {
                return $service.assignments[$Matches[1]] | Where-Object id -eq $Matches[2]
            }
            '^DELETE /([^/]+)/assignments/(.+)$' {
                $service.assignments[$Matches[1]] = @($service.assignments[$Matches[1]] | Where-Object id -ne $Matches[2])
                return
            }
            '^POST /([^/]+)/assign$' {
                $items = ($Body | ConvertFrom-Json -AsHashtable).mobileAppAssignments
                foreach ($item in $items) { $item.id = $item.target.'@odata.type' }
                $service.assignments[$Matches[1]] = $items
                return
            }
            default { throw "Unexpected Graph request $route" }
        }
    }
    function New-Entry($id,$name,$bundle) {
        @{ id=$id; displayName=$name; primaryBundleId=$bundle; primaryBundleVersion='1.0'
           publishingState='published'; isAssigned=$true }
    }
    function New-Scope($ring) {
        @{ id='include'; intent='required'; target=@{ '@odata.type'='#microsoft.graph.allDevicesAssignmentTarget'
            deviceAndAppManagementAssignmentFilterType='include'
            deviceAndAppManagementAssignmentFilterId='11111111-1111-1111-1111-111111111111' }
            settings=@{ notifications=$ring } }
        @{ id='exclude'; intent='required'; target=@{ '@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget'
            groupId='22222222-2222-2222-2222-222222222222' } }
    }
    function Get-Scope($items) {
        foreach ($item in ($items | Sort-Object id)) {
            $target = $item.target
            "$($item.intent)|$($target.'@odata.type')|$($target.groupId)|$($target.deviceAndAppManagementAssignmentFilterType)|$($target.deviceAndAppManagementAssignmentFilterId)|$($item.settings.notifications)"
        }
    }

    $failures = @()
    foreach ($book in $false,$true) {
        $more = @('sameCustom','sameCustomPlace','legacyTeams','legacyPassword')
        if ($book) { $more += 'sameCustomMissingState','sameCustomMissingVersion','sameCustomRemove','sameCustomRemovePlace' }
        $variants = @{
            invisible=@('Reader',"Reader`u{200B}")
            superscript=@('Reader 2','Reader ²')
            circled=@('Reader 1','Reader ①')
            space=@('Reader 1',"Reader`u{A0}1")
            cyrillic=@('Reader','Reаder') # Cyrillic small a
        }
        $more += @($variants.Keys) + @('twoRings','mixedDraft','caseOnly','sharedLookalike','accentOnly','oldAccent','accentPair','accentReport','accentCatalog','invalidName','invalidCatalog')
        if (!$book) { $more += 'trailing','localOther','prefixMissing','suffixMissing','prefixDry','suffixDry' }
        foreach ($style in 'Plain','Prefix','Suffix') {
            if ($book -and $style -ne 'Plain') { continue }
            foreach ($inventory in 'One','Other','Both','Versions') { $more += "shared$style$inventory" }
        }
        foreach ($case in @('pilot','inPlace','current','both','older','equal','two','pilotDraft','exactDraft',
            'prefixSuffix','only','onlyPlace','several','severalPlace','upload','uploadSeveral','shared','sharedOnly','corrected','onlyDraft') + $more) {
            if ($book -and $case -in 'prefixSuffix','upload','uploadSeveral') { continue }
            $name = 'Reader'
            $bundle = 'test.reader'
            $options = @{ UpdateAll=$true; NonInteractive=$true; CopyAssignments=$true }
            if ($case -like 'upload*') { $options = @{ Upload='reader'; PreserveAssignments=$true } }
            if ($case -eq 'prefixSuffix') { $options.AppNamePrefix='Corp-'; $options.AppNameSuffix='-Stable' }
            if ($case -like 'shared*') { $name='Mozilla Firefox'; $bundle='org.mozilla.firefox' }
            $ordinary = $case -match '^shared(Plain|Prefix|Suffix)(One|Other|Both|Versions)$'
            if ($ordinary) { $inventory = $Matches[2] }
            if ($case -match '^(shared)?Prefix(?!Suffix)') { $options.AppNamePrefix='Corp-' }
            if ($case -match '^(shared)?Suffix') { $options.AppNameSuffix='-Stable' }
            if ($case -like '*Dry') { $options.DryRun=$true }
            if ($case -eq 'legacyTeams') { $name='Microsoft Office BusinessPro'; $bundle='com.microsoft.autoupdate2' }
            if ($case -eq 'legacyPassword') { $name='1Password'; $bundle='com.1password.1password' }
            if ($variants.ContainsKey($case)) { $name = $variants[$case][0] }
            if ($case -in 'accentOnly','oldAccent') { $name = 'Café' }
            if ($case -eq 'accentCatalog') { $bundle = 'org.mozilla.firefox' }
            if ($case -eq 'localOther') {
                Set-Content ./local.pkg 'fixture'
                $options = @{ LocalFilePath='./local.pkg'; LocalFileAppName=$name; LocalFileVersion='2.0'; LocalFileBundleID=$bundle }
            }
            $exact = "$($options.AppNamePrefix)$name$($options.AppNameSuffix)"
            $fixtures = @{ reader=@{ name=$name; bundleId=$bundle; version='2.0'; fileName='reader.pkg'; url='https://example.invalid/app.pkg' } }
            if ($case -like 'shared*') {
                $fixtures.esr = $fixtures.reader.Clone()
                $fixtures.esr.name = 'Mozilla Firefox ESR'
            }
            if ($case -eq 'accentCatalog') {
                $fixtures.other = $fixtures.reader.Clone()
                $fixtures.other.name = "Cafe`u{301}"
            }
            if ($case -eq 'invalidCatalog') {
                $fixtures.invalid = $fixtures.reader.Clone()
                $fixtures.invalid.name = 'Broken' + [char]0xD800
            }
            if ($case -eq 'legacyTeams') {
                $fixtures.teams = $fixtures.reader.Clone()
                $fixtures.teams.name = 'Microsoft Teams'
                $fixtures.teams.bundleId = 'com.microsoft.teams2'
            }
            $urls = [ordered]@{}
            foreach ($key in $fixtures.Keys) { $urls[$key] = "$gitHubRespositoryRawUrl/main/Apps/$key.json" }
            $githubJsonUrls = @($urls.Values)
            $service = @{ calls=@(); created=0
                apps=@{ prod=(New-Entry prod $exact $bundle); pilot=(New-Entry pilot "$name-Pilot" $bundle) }
                assignments=@{ prod=@(); pilot=@(New-Scope 'hideAll') } }
            $service.apps.prod.isAssigned = $false
            $service.apps.pilot.primaryBundleVersion = '1.5'
            if ($ordinary) {
                $esr = "$($options.AppNamePrefix)Mozilla Firefox ESR$($options.AppNameSuffix)"
                $service.apps.Remove('pilot')
                $service.apps.prod.primaryBundleVersion = '2.0'
                if ($inventory -ne 'One') {
                    $service.apps.extra = New-Entry extra $esr $bundle
                    $service.apps.extra.primaryBundleVersion = '2.0'
                }
                if ($inventory -eq 'Other') { $service.apps.Remove('prod') }
                if ($inventory -eq 'Versions') { $service.apps.prod = New-Entry prod $esr $bundle }
            }
            if ($case -match '(Missing|Dry)$') { $service.apps.Remove('prod') }
            if ($case -eq 'legacyTeams') { $service.apps.pilot.displayName = 'Microsoft Teams' }
            if ($case -eq 'legacyPassword') { $service.apps.pilot.displayName = '1Password 7' }
            if ($case -like 'sameCustom*') {
                $service.apps.Remove('prod')
                $service.apps.extra = New-Entry extra 'Reader-Pilot' $bundle
                $service.apps.extra.primaryBundleVersion = '1.8'
                $service.apps.extra.isAssigned = $false
                $service.assignments.extra = @()
            }
            if ($case -eq 'shared') {
                $service.apps.extra = New-Entry extra 'Mozilla Firefox ESR' $bundle
                $service.apps.extra.primaryBundleVersion = '2.0'
            }
            if ($case -in 'only','onlyPlace','several','severalPlace','upload','uploadSeveral','sharedOnly','onlyDraft') { $service.apps.Remove('prod') }
            if ($case -in 'pilotDraft','onlyDraft') { $service.apps.pilot.publishingState='processing' }
            $UseExistingIntuneApp = $case -in 'inPlace','onlyPlace','severalPlace','sameCustomPlace','sameCustomRemovePlace','accentOnly','accentPair','invalidName','invalidCatalog'
            if ($UseExistingIntuneApp) { $options.UseExistingIntuneApp=$true }
            if ($case -in 'several','severalPlace','uploadSeveral') {
                $service.apps.extra = New-Entry extra 'Company Reader' $bundle
                $service.assignments.extra = @(New-Scope 'showAll')
            }
            if ($variants.ContainsKey($case)) { $service.apps.pilot.displayName = $variants[$case][1] }
            if ($case -in 'trailing','localOther','twoRings','mixedDraft','sharedLookalike','accentOnly','oldAccent','accentPair','accentCatalog') { $service.apps.Remove('prod') }
            switch ($case) {
                invalidName { $service.apps.pilot.displayName = 'Broken' + [char]0xD800 }
                accentCatalog { $service.apps.pilot.displayName = 'Café'; $service.apps.pilot.primaryBundleVersion = '2.0' }
                { $_ -in 'accentPair','accentReport' } {
                    $service.apps.pilot.displayName = "Cafe`u{301}"
                    $service.apps.extra = New-Entry extra 'Café' $bundle
                    $service.apps.extra.primaryBundleVersion = '1.8'
                    $service.apps.extra.isAssigned = $false
                }
                caseOnly { $service.apps.prod.displayName = 'READER' }
                trailing { $service.apps.pilot.displayName = 'Reader ' }
                oldAccent { $service.apps.pilot.displayName = "Cafe`u{301}"; $service.apps.pilot.primaryBundleId = 'test.old' }
                accentOnly { $service.apps.pilot.displayName = "Cafe`u{301}" }
                sharedLookalike { $service.apps.pilot.displayName = "Mozilla Firefox ESR`u{200B}" }
                twoRings {
                    $service.apps.pilot.displayName = 'Reader Ring 1'
                    $service.apps.extra = New-Entry extra 'Reader Ring ①' $bundle
                }
                sameCustomMissingState { $service.apps.extra.Remove('publishingState') }
                sameCustomMissingVersion { $service.apps.extra.Remove('primaryBundleVersion') }
                mixedDraft {
                    $service.apps.pilot.publishingState = 'processing'
                    $service.apps.extra = New-Entry extra 'Company Reader' $bundle
                }
                current { $service.apps.pilot.primaryBundleVersion='2.0' }
                older { $service.apps.pilot.primaryBundleVersion='0.5' }
                equal { $service.apps.pilot.primaryBundleVersion='1.0' }
                two { $service.apps.extra=New-Entry extra 'Reader-Test' $bundle; $service.apps.extra.primaryBundleVersion='3.0' }
                both { $service.assignments.prod=@(New-Scope 'showAll'); $service.apps.prod.isAssigned=$true }
                exactDraft { $service.apps.prod.publishingState='processing' }
                corrected { $service.apps.prod.primaryBundleId='test.previous' }
            }
            $before = ConvertTo-Json @($service.apps.pilot,$service.apps.extra,$service.assignments.pilot,$service.assignments.extra) -Depth 10
            $scope = (Get-Scope $service.assignments.prod | Sort-Object) -join ','
            $MaxAppsPerRun = 10
            $CopyAssignments = $true
            $LASTEXITCODE = 0
            if ($book) { $log = & ./IntuneBrew_Runbook.ps1 *>&1 | Out-String }
            else { $log = & ./IntuneBrew.ps1 @options *>&1 | Out-String }
            $after = ConvertTo-Json @($service.apps.pilot,$service.apps.extra,$service.assignments.pilot,$service.assignments.extra) -Depth 10
            $ok = !$LASTEXITCODE -and $log -notmatch 'Unexpected Graph|Upload failed|Error fetching|Failed uploads:'
            if ($variants.ContainsKey($case)) {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match '/pilot\b') -and
                    $service.created -eq 1 -and !$service.assignments.new1.Count -and $log.Contains($variants[$case][1])
            }
            elseif ($case -eq 'accentOnly') {
                $ok = $ok -and $service.apps.pilot.primaryBundleVersion -eq '2.0' -and !$service.created -and
                    $log -notmatch 'other names|NOT updated|skipped'
            }
            elseif ($case -eq 'oldAccent') {
                $ok = $ok -and $before -ceq $after -and $log -match 'Skipped because the bundle ID differs from the catalog'
            }
            elseif ($case -eq 'accentCatalog') {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match 'POST|PATCH|DELETE') -and
                    $log -notmatch 'Ambiguous bundle ID|other names|NOT updated|skipped'
            }
            elseif ($book -and ($case -like 'sameCustom*' -or $case -in 'accentPair','several','severalPlace','mixedDraft')) {
                $details = foreach ($entry in $service.apps.Values) {
                    $version = $entry.primaryBundleVersion ?? 'unknown'
                    $state = $entry.publishingState ?? 'unknown'
                    "'$($entry.displayName)' (entry $($entry.id), version $version, state $state)"
                }
                $wait = if ($case -in 'mixedDraft','sameCustomMissingState') { 'Wait for any uploads to finish. ' }
                $expected = "Reader is NOT updated. Multiple entries share bundle ID 'test.reader' and none has the exact name: $($details -join ', '). ${wait}Check the assignments of each entry first. Then rename the entry you want to keep updated to 'Reader', or remove the entries you no longer need so that only one is left. Until then, every run skips this app."
                $ok = $ok -and $before -ceq $after -and !$service.created -and
                    !($service.calls -match 'POST|PATCH|DELETE|/(pilot|extra)\b') -and $log.Contains($expected)

                if ($case -in 'sameCustom','sameCustomPlace','sameCustomRemove','sameCustomRemovePlace') {
                    $service.apps.extra.displayName = 'Reader Old'
                    $retry = & ./IntuneBrew_Runbook.ps1 *>&1 | Out-String
                    $ok = $ok -and $retry.Contains($expected.Replace("'Reader-Pilot' (entry extra", "'Reader Old' (entry extra")) -and
                        !($service.calls -match 'POST|PATCH|DELETE|/(pilot|extra)\b')

                    if ($case -like '*Remove*') {
                        $service.apps.Remove('extra')
                        $service.assignments.Remove('extra')
                    }
                    else { $service.apps.pilot.displayName = 'Reader' }
                    $other = ConvertTo-Json @($service.apps.extra,$service.assignments.extra) -Depth 10
                    $pilotScope = (Get-Scope $service.assignments.pilot | Sort-Object) -join ','
                    $result = & ./IntuneBrew_Runbook.ps1 *>&1 | Out-String
                    $ok = $ok -and !$LASTEXITCODE -and $result -notmatch 'NOT updated|Unexpected Graph|Upload failed|Failed uploads:' -and
                        !($service.calls -match '/extra\b') -and $other -ceq (ConvertTo-Json @($service.apps.extra,$service.assignments.extra) -Depth 10)
                    if ($UseExistingIntuneApp) {
                        $ok = $ok -and !$service.created -and $service.apps.pilot.primaryBundleVersion -eq '2.0' -and
                            ((Get-Scope $service.assignments.pilot | Sort-Object) -join ',') -ceq $pilotScope
                    }
                    else {
                        $ok = $ok -and $service.created -eq 1 -and $service.apps.new1.displayName -ceq 'Reader' -and
                            $service.apps.new1.primaryBundleVersion -eq '2.0' -and !$service.assignments.pilot.Count -and
                            ((Get-Scope $service.assignments.new1 | Sort-Object) -join ',') -ceq $pilotScope
                    }
                }
            }
            elseif ($case -in 'accentPair','accentReport') {
                $ok = $ok -and $before -ceq $after -and $log.Contains('Café') -and !$log.Contains("Cafe`u{301}") -and
                    !($service.calls -match '/(pilot|extra)\b')
            }
            elseif ($case -in 'invalidName','invalidCatalog') {
                $ok = $ok -and $log -match 'invalid Unicode' -and $service.apps.prod.primaryBundleVersion -eq '2.0' -and
                    !($service.calls -match '/pilot\b')
            }
            elseif ($case -in 'trailing','localOther','twoRings','mixedDraft','sharedLookalike') {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match 'POST|PATCH|DELETE') -and
                    $log.Contains($service.apps.pilot.displayName)
                if ($case -in 'twoRings','mixedDraft') { $ok = $ok -and $log.Contains($service.apps.extra.displayName) }
                if ($case -eq 'trailing') { $ok = $ok -and $log.Contains("'Reader '") -and $log.Contains("'Reader'") -and $log -match 'match exactly' }
                if ($case -eq 'localOther') { $ok = $ok -and $log -match '-LocalFileAppName' -and $log -notmatch 'exact channel name' }
            }
            elseif ($ordinary) {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match 'POST|PATCH|DELETE') -and
                    $log -notmatch 'ignoring other names|NOT updated|skipped|Ambiguous bundle|Only other names'
            }
            elseif ($case -match '(Missing|Dry)$') {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match 'POST|PATCH|DELETE') -and
                    $log.Contains("Skipped unresolved apps: $exact.") -and $log.Contains('Reader-Pilot') -and
                    $log -notmatch 'All apps are up-to-date'
            }
            elseif ($case -like 'legacy*') {
                $ok = $ok -and $before -ceq $after -and !$service.assignments.new1.Count -and
                    $service.apps.new1.displayName -eq $name -and $log.Contains($service.apps.pilot.displayName)
            }
            elseif ($book -and $case -eq 'onlyPlace') {
                $ok = $ok -and !$service.created -and $service.apps.pilot.primaryBundleVersion -eq '2.0' -and
                    $service.apps.pilot.displayName -eq 'Reader-Pilot' -and
                    ((Get-Scope $service.assignments.pilot | Sort-Object) -join ',') -eq ((Get-Scope (New-Scope 'hideAll') | Sort-Object) -join ',')
            }
            elseif ($book -and $case -eq 'only') {
                # With no exact entry the Runbook retains its unique published ID fallback.
                $ok = $ok -and $service.apps.new1.primaryBundleVersion -eq '2.0' -and !$service.assignments.pilot.Count -and
                    ((Get-Scope $service.assignments.new1 | Sort-Object) -join ',') -eq ((Get-Scope (New-Scope 'hideAll') | Sort-Object) -join ',')
            }
            else {
                $ok = $ok -and $before -ceq $after -and !($service.calls -match '/(pilot|extra)\b')
                if ($case -eq 'two') { $ok = $ok -and $log -match 'Reader-Test' }
                if ($case -in 'several','severalPlace','uploadSeveral') {
                    $ok = $ok -and $log -match 'Reader-Pilot' -and $log -match 'Company Reader'
                }
                if ($case -in 'sameCustom','sameCustomPlace','only','onlyPlace','several','severalPlace','onlyDraft','exactDraft','sharedOnly','corrected') {
                    $ok = $ok -and !($service.calls -match 'POST|PATCH|DELETE') -and $log -match 'Pilot|unpublished|Ambiguous'
                }
                elseif ($case -eq 'inPlace') {
                    $ok = $ok -and !$service.created -and $service.apps.prod.primaryBundleVersion -eq '2.0'
                }
                else {
                    $ok = $ok -and $service.created -eq 1 -and $service.apps.new1.displayName -eq $exact -and
                        $service.apps.new1.primaryBundleVersion -eq '2.0' -and !$service.assignments.prod.Count -and
                        ((Get-Scope $service.assignments.new1 | Sort-Object) -join ',') -ceq $scope -and $log -match 'Pilot'
                }
            }
            if (!$ok) {
                $failures += "Runbook=$book/$case"
                if ($failures.Count -eq 1) { Write-Host "$($service.calls) $log" }
            }
        }
    }
    if ($failures.Count) { throw "Exact-name failures: $($failures -join ', ')" }
    Write-Host 'Exact names, assignment scopes, shared bundles and drafts passed.'
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $root -Recurse -Force
}
