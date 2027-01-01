param($ConfigFile, $Upload, [switch]$UpdateAll, [switch]$NonInteractive, [switch]$UseExistingIntuneApp, [switch]$PreserveAssignments)
$ErrorActionPreference = 'Stop'
$root = Join-Path ([IO.Path]::GetTempPath()) ('bundle-' + [guid]::NewGuid())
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
                'UploadFileToAzureStorage','Get-AppCveInfo','Get-RunbookCveAssessment',
                'Clear-MemoryAggressively','Is-ValidUrl','Get-GitHubAppInfo') {
                $node.Extent.Text
            }
        }
        $main = $source.Substring($source.IndexOf('# Retrieve Intune app versions'))
        $main = $main -replace '(?m)^ +\[System.GC\]::(Collect|WaitForPendingFinalizers)\(\)', ''
        if ($file -eq 'IntuneBrew.ps1') {
            $start = $source.LastIndexOf('# Fetch supported apps from GitHub repository')
            $selection = $source.Substring($start,$source.IndexOf('function Read-BoundedCveContent')-$start)
            $main = $ast.ParamBlock.Extent.Text + "`n" + ($functions -join "`n") + "`n" + $selection + $main
        }
        else { $main = ($functions -join "`n") + "`n" + $main }
        Set-Content (Join-Path $root $file) $main
    }

    $gitHubRespositoryRawUrl = 'https://raw.githubusercontent.com/ugurkocde/IntuneBrew'
    function Invoke-RestMethod { [pscustomobject]$urls }
    function Get-GitHubAppInfo { $fixtures[[IO.Path]::GetFileNameWithoutExtension($args[0])] }
    function Is-ValidUrl { $true }
    function Start-Sleep {}
    function Disconnect-MgGraph {}
    function Clear-MemoryAggressively {}
    function Get-AppCveInfo { @{ vulnerabilities=@() } }
    function Get-RunbookCveAssessment { @{ Held=$false } }
    function Get-PSDrive { @{ Free=2GB } }
    function Invoke-WebRequest { @{ Headers=@{ 'Content-Length'=1 } } }
    function Read-Host { if ($answers.Count) { $answers.Dequeue() } else { 'n' } }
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
    function UploadFileToAzureStorage {}
    function Add-IntuneAppLogo {}
    function Invoke-MgGraphRequest {
        param($Method,$Uri,$Body)
        $route = "$Method " + ($Uri -replace '^.*/mobileApps','')
        $service.calls += $route
        switch -Regex ($route) {
            '^GET \?' {
                if ($Uri -match 'macOsVppApp') { return @{ value=@($service.vpp | Where-Object { $_ }) } }
                return @{ value=@($service.apps.Values) }
            }
            '^POST $' {
                $id = 'new' + (++$service.created)
                $service.apps[$id] = $Body | ConvertFrom-Json -AsHashtable
                $service.apps[$id].id = $id
                $service.apps[$id].publishingState = 'notPublished'
                if ($service.lostCreate) { throw 'Lost reply' }
                return @{ id=$id }
            }
            '^GET /[^/]+/.+/files/content$' {
                if ($service.committed) { return @{ uploadState='commitFileSuccess'; isCommitted=$true } }
                return @{ uploadState='azureStorageUriRequestSuccess'; azureStorageUri='https://example.invalid/storage' }
            }
            '^POST /[^/]+/.+/commit$' { $service.committed = $true; return }
            '^GET /([^/]+)$' {
                if ($service.statusFailures -gt 0) { $service.statusFailures--; throw 'HTTP 503' }
                return $service.apps[$Matches[1]]
            }
            '^POST /[^/]+/.+/(contentVersions|files)$' { return @{ id='content' } }
            '^PATCH /([^/]+)$' {
                $entry = $service.apps[$Matches[1]]
                $data = $Body | ConvertFrom-Json
                $entry.primaryBundleVersion = $data.primaryBundleVersion
                $entry.primaryBundleId = $data.primaryBundleId
                $entry.publishingState = 'published'
                $entry.committedContentVersion = $data.committedContentVersion
                if ($service.lostPatch) { throw 'Lost reply' }
                return
            }
            default { throw "Unexpected Graph request $route" }
        }
    }
    function New-Entry($id,$name,$bundle) {
        @{ id=$id; displayName=$name; primaryBundleId=$bundle; primaryBundleVersion='1.0'
           publishingState='published'; isAssigned=$true }
    }
    function New-Manifest($name,$bundle) {
        @{ name=$name; bundleId=$bundle; version='2.0'; fileName='fixture.pkg'; url='https://example.invalid/fixture.pkg' }
    }
    function New-Service {
        @{ apps=@{ old=(New-Entry old Reader test.old) }; created=0; calls=@()
           assignments=@{ old=@(
               @{ intent='required'; target=@{ '@odata.type'='#microsoft.graph.allDevicesAssignmentTarget'
                   deviceAndAppManagementAssignmentFilterType='include'
                   deviceAndAppManagementAssignmentFilterId='11111111-1111-1111-1111-111111111111' }
                  settings=@{ notifications='showAll' } }
               @{ intent='required'; target=@{ '@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget'
                   groupId='22222222-2222-2222-2222-222222222222' } }
           ) } }
    }
    function Invoke-Case($options,[switch]$Runbook,$Selection='reader',[switch]$ExpectFailure) {
        $urls = [ordered]@{}
        foreach ($key in $fixtures.Keys) { $urls[$key] = "$gitHubRespositoryRawUrl/main/Apps/$key.json" }
        $githubJsonUrls = @($urls.Values)
        $MaxAppsPerRun = 10
        $answers = [Collections.Queue]::new(@($Selection,'y','n','n'))
        if ($options.BulkUpload) { $null = $answers.Dequeue() }
        $service.calls = @()
        $service.committed = $false
        $before = ConvertTo-Json @($service.apps.old,$service.assignments) -Depth 10
        $global:LASTEXITCODE = 0
        if ($Runbook) {
            $UseExistingIntuneApp = $true
            $log = & ./IntuneBrew_Runbook.ps1 *>&1 | Out-String
        }
        else { $log = & ./IntuneBrew.ps1 @options *>&1 | Out-String }
        if ($LASTEXITCODE -ne [int]$ExpectFailure.IsPresent -or $log -match 'Unexpected Graph|Error fetching' -or
            ($service.calls -match '/old\b|/assign') -or
            $before -cne (ConvertTo-Json @($service.apps.old,$service.assignments) -Depth 10)) {
            throw "Unexpected changes or failure ($LASTEXITCODE, $ExpectFailure): $($service.calls) $log"
        }
        $log
    }

    $fixtures = @{ reader=(New-Manifest Reader test.new) }
    # The real tenant runner starts this fixture in a fresh process for each configuration.
    if ($ConfigFile) {
        $scenario = (Get-Content $ConfigFile -Raw | ConvertFrom-Json).scenario
        $service = New-Service
        if ($scenario -eq 'mixed') {
            $fixtures.notes = New-Manifest Notes test.notes
            $service.apps.notes = New-Entry notes Notes test.notes
        }
        if ($scenario -eq 'current') {
            $service.apps.old.primaryBundleId = 'test.new'
            $service.apps.old.primaryBundleVersion = '2.0'
        }
        if ($scenario -in 'vpp','vppOld') {
            $service.vpp = New-Entry vpp Reader test.vpp
            if ($scenario -eq 'vpp') { $service.apps.Remove('old') }
        }
        $output = Invoke-Case $PSBoundParameters
        $output
        if ($service.vpp -and ($service.created -or $output -notmatch 'Managed via Apple VPP - skipping' -or
            ($output -match 'bundle ID also differs from the catalog.*entries: old') -ne ($scenario -eq 'vppOld'))) { throw $output }
        if ($scenario -eq 'mixed' -and $service.created -ne 1) { throw "Missing upload for $scenario" }
        return
    }

    $batch = Join-Path $PSScriptRoot '../Invoke-IntuneBrewBatch.ps1'
    $cli = Get-Content (Join-Path $PSScriptRoot '../IntuneBrew.ps1') -Raw
    foreach ($signal in 'Skipped unresolved apps: ','Completed with assignment warnings for ') {
        if (!$cli.Contains('Write-Warning "' + $signal)) { throw "Invoke-IntuneBrewBatch.ps1 depends on '$signal'" }
    }
    foreach ($scenario in 'old','mixed','publish','current','vppOld','vpp') {
        @{ tenantId='11111111-1111-1111-1111-111111111111'; appId='22222222-2222-2222-2222-222222222222'
           clientSecret='dummy'; scenario=$scenario } | ConvertTo-Json | Set-Content ./config.json
        @{ tenants=@(@{ name=$scenario; configFile='config.json' }) } | ConvertTo-Json -Depth 3 | Set-Content ./tenants.json
        $options = if ($scenario -in 'publish','vppOld','vpp') { @{Upload='reader'; PreserveAssignments=$true} } else { @{UpdateAll=$true} }
        $summary = Join-Path $root "$scenario.json"
        & $batch -TenantManifest ./tenants.json -IntuneBrewPath $PSCommandPath -SummaryPath $summary @options
        $result = (Get-Content $summary -Raw | ConvertFrom-Json).tenants[0]
        $expected = switch ($scenario) { publish { 'Assignment warning' } current { 'Succeeded' } vpp { 'Succeeded' } default { 'Incomplete' } }
        if ($result.ExitCode -ne 0 -or $result.Status -ne $expected -or
            $result.SkippedApps -ne ($expected -eq 'Incomplete') -or $result.AssignmentWarning -ne ($expected -eq 'Assignment warning')) {
            throw "$scenario expected $expected, got $result"
        }
    }

    $service = New-Service
    $service.apps.unknown = New-Entry unknown Reader $null
    $log = Invoke-Case @{Upload='reader'}
    if ($log -notmatch 'There are now 3 apps with the same name') { throw $log }

    foreach ($options in @(@{Upload='reader'},@{Upload='reader','reader'; NonInteractive=$true; CopyAssignments=$true},
        @{Upload='reader'; PreserveAssignments=$true},@{Upload='reader'; UseExistingIntuneApp=$true},
        @{BulkUpload='1'},@{})) {
        $service = New-Service
        $log = Invoke-Case $options
        if ($service.created -ne 1 -or $service.apps.new1.primaryBundleId -ne 'test.new' -or
            $service.apps.new1.publishingState -ne 'published' -or
            $log -notmatch 'same name.*new1.*test.new.*old.*test.old.*same product.*exclusions.*filters.*settings.*Only then remove') {
            throw "Expected a separate publication with migration instructions: $log"
        }
        $null = Invoke-Case @{Upload='reader'}
        if ($service.created -ne 1 -or ($service.calls -match 'POST|PATCH')) { throw 'Duplicate upload' }
    }
    $log = Invoke-Case @{Upload='reader'; UseExistingIntuneApp=$true}
    if ($service.created -ne 1 -or ($service.calls -match 'POST|PATCH')) { throw $log }
    $fixtures.reader.version = '3.0'
    $log = Invoke-Case @{Upload='reader'; UseExistingIntuneApp=$true}
    if ($service.apps.new1.primaryBundleVersion -ne '3.0' -or $service.created -ne 1) { throw $log }
    $fixtures.reader.version = '2.0'

    $service = New-Service
    $service.apps.extra = New-Entry extra Notes test.legacy
    $fixtures.notes = New-Manifest Notes test.notes
    foreach ($book in $false,$true) {
        $log = Invoke-Case @{UpdateAll=$true} -Runbook:$book
        if ($log -notmatch 'Reader skipped.*entries: old.*Catalog key: reader' -or
            $log -notmatch 'Notes skipped.*entries: extra.*Catalog key: notes' -or
            $log -notmatch 'Reader \(./IntuneBrew.ps1 -Upload reader\)' -or $log -notmatch 'Notes \(./IntuneBrew.ps1 -Upload notes\)' -or
            $log -notmatch '2 apps \((Notes, Reader|Reader, Notes)\)' -or ($service.calls -match 'POST|PATCH')) { throw $log }
    }
    $log = Invoke-Case @{} -Selection all
    if ($log -notmatch '2 apps' -or ($service.calls -match 'POST|PATCH')) { throw $log }
    $fixtures.Remove('notes')

    $service = New-Service
    $service.lostPatch = $true
    $log = Invoke-Case @{Upload='reader'; NonInteractive=$true} -ExpectFailure
    if ($service.created -ne 1 -or @($service.calls -match '^PATCH').Count -ne 1 -or
        ($service.calls -match '^GET /new1$|DELETE') -or $log -notmatch 'Lost reply' -or $log -match 'same product') { throw $log }
    $log = Invoke-Case @{Upload='reader'}
    if ($service.created -ne 1 -or ($service.calls -match 'POST|PATCH|DELETE')) { throw $log }
    $service = New-Service
    $service.statusFailures = 1
    $log = Invoke-Case @{Upload='reader'}
    if ($service.created -ne 1 -or @($service.calls -match '^PATCH').Count -ne 1 -or
        @($service.calls -match '^GET /new1$').Count -ne 2 -or $log -notmatch 'same product') { throw $log }
    $service = New-Service
    $service.statusFailures = 60
    $log = Invoke-Case @{Upload='reader'; NonInteractive=$true} -ExpectFailure
    if ($service.created -ne 1 -or $log -notmatch 'Publication unresolved' -or
        $log -match 'same product' -or ($service.calls -match 'DELETE')) { throw $log }
    $service = New-Service
    $service.lostCreate = $true
    $log = Invoke-Case @{Upload='reader'; NonInteractive=$true} -ExpectFailure
    if ($service.created -ne 1 -or $log -notmatch 'Lost reply' -or $log -match 'same product') { throw $log }
    $log = Invoke-Case @{Upload='reader'}
    if ($service.created -ne 1 -or $log -notmatch 'entry new1') { throw $log }

    $service = New-Service
    $special = "O'Brien$([char]0x2019)`"`$``"
    $options = @{UpdateAll=$true; AppNamePrefix="$special-"; AppNameSuffix="-$special"}
    $service.apps.old.displayName = "$special-Reader-$special"
    $log = Invoke-Case $options
    $command = [regex]::Match($log, '\(\./IntuneBrew.ps1 (.+)\) to publish').Groups[1].Value
    $errors = $null
    $parsed = [Management.Automation.Language.Parser]::ParseInput("Upload-App $command",[ref]$null,[ref]$errors)
    $parts = $parsed.EndBlock.Statements[0].PipelineElements[0].CommandElements
    if ($errors -or $parts.Count -ne 7 -or $parts[1].ParameterName -ne 'Upload' -or $parts[2].Value -cne 'reader' -or
        $parts[3].ParameterName -ne 'AppNamePrefix' -or $parts[4].Value -cne $options.AppNamePrefix -or
        $parts[5].ParameterName -ne 'AppNameSuffix' -or $parts[6].Value -cne $options.AppNameSuffix) { throw $log }
    $options.Remove('UpdateAll')
    $options.Upload = 'reader'
    $log = Invoke-Case $options
    if ($service.apps.new1.displayName -ne $service.apps.old.displayName) { throw $log }

    # Neither a different deployment nor a same-name foreign product is a source.
    $service = New-Service
    $service.apps.old.primaryBundleVersion = '99'
    $service.apps.custom = New-Entry custom 'Company Reader' test.new
    $log = Invoke-Case @{Upload='reader'; UseExistingIntuneApp=$true}
    if ($service.apps.custom.primaryBundleVersion -ne '1.0' -or $service.created -ne 1 -or $log -notmatch 'Company Reader') { throw $log }

    foreach ($missing in 'null','empty','absent') {
        foreach ($mode in 'cli','unattended','dry','upload','bulk','name','number','all','runbook') {
            $service = New-Service
            $service.apps.Remove('old')
            $service.apps.unnamed = New-Entry unnamed $null test.new
            if ($missing -eq 'empty') { $service.apps.unnamed.displayName = '' }
            if ($missing -eq 'absent') { $service.apps.unnamed.Remove('displayName') }
            $service.apps.unrelated = New-Entry unrelated $null test.unrelated
            $options = switch ($mode) {
                'cli' { @{UpdateAll=$true} }
                'unattended' { @{UpdateAll=$true; NonInteractive=$true} }
                'dry' { @{UpdateAll=$true; DryRun=$true} }
                'upload' { @{Upload='reader'} }
                'bulk' { @{BulkUpload='1'} }
                default { @{} }
            }
            $selection = switch ($mode) { 'number' { '1' } 'all' { 'all' } default { 'reader' } }
            $log = Invoke-Case $options -Runbook:($mode -eq 'runbook') -Selection $selection
            if ([regex]::Matches($log,'has no name in Intune').Count -ne 1 -or
                $log -notmatch "Entry unnamed has no name in Intune.*Reader.*test.new" -or $log -match 'Index operation failed' -or
                ($mode -eq 'runbook' -and $service.apps.unnamed.primaryBundleVersion -ne '2.0') -or
                ($mode -in 'upload','bulk','name','number' -and !$service.created)) { throw "$mode/$missing $log" }
        }
    }

    $service = New-Service
    $service.apps.Remove('old')
    $service.apps.unnamed = New-Entry unnamed $null test.new
    $service.apps.pilot = New-Entry pilot 'Reader Pilot' test.new
    $service.apps.pilot.primaryBundleVersion = '1.5'
    $log = Invoke-Case @{} -Runbook
    $details = foreach ($entry in $service.apps.Values) {
        if ($entry.id -eq 'unnamed') { 'no name (entry unnamed, version 1.0, state published)' }
        else { "'Reader Pilot' (entry pilot, version 1.5, state published)" }
    }
    $expected = "Reader is NOT updated. Multiple entries share bundle ID 'test.new' and none has the exact name: $($details -join ', '). Check the assignments of each entry first. Then rename the entry you want to keep updated to 'Reader', or remove the entries you no longer need so that only one is left. Until then, every run skips this app."
    if ($log -notmatch 'Entry unnamed has no name in Intune' -or !$log.Contains($expected) -or
        ($service.calls -match 'POST|PATCH|DELETE') -or $service.apps.unnamed.primaryBundleVersion -ne '1.0' -or
        $service.apps.pilot.primaryBundleVersion -ne '1.5') { throw $log }

    foreach ($mode in 'cli','runbook','dry') {
        $book = $mode -eq 'runbook'
        $auto = @{ UpdateAll=$true; DryRun=($mode -eq 'dry'); UseExistingIntuneApp=$true }
        $service = New-Service
        $log = Invoke-Case $auto -Runbook:$book
        if (($service.calls -match 'POST|PATCH') -or [regex]::Matches($log,'Skipped because the bundle ID differs from the catalog').Count -ne 1 -or
            $log -notmatch 'Reader skipped.*bundle ID differs.*entries: old.*Verify the product and release channel first.*Catalog key: reader' -or
            $log -notmatch '1 app.*Reader.*-Upload reader' -or ($book -and $log -notmatch 'IntuneBrew.ps1 -Upload')) { throw $log }
        $service.apps.current = New-Entry current Reader test.new
        $service.apps.current.publishingState = 'processing'
        $log = Invoke-Case $auto -Runbook:$book
        if ($log -notmatch 'bundle ID also differs from the catalog.*entries: old' -or $log -notmatch 'entry current.*processing' -or ($service.calls -match 'POST|PATCH')) { throw $log }
        $log = Invoke-Case @{Upload='reader'}
        if ($log -notmatch 'bundle ID also differs from the catalog.*entries: old' -or $log -notmatch 'entry current.*processing' -or ($service.calls -match 'POST|PATCH')) { throw $log }
        $service.apps.current.publishingState = 'published'
        if ($mode -eq 'dry') { continue }
        foreach ($both in $true,$false) {
            if (!$both) { $service.apps.Remove('old') }
            $service.apps.current.primaryBundleVersion = '1.0'
            $log = Invoke-Case $auto -Runbook:$book
            if ($service.apps.current.primaryBundleVersion -ne '2.0' -or $service.created) { throw $log }
        }
    }
    foreach ($pair in @(
        @('Microsoft Teams','com.microsoft.teams2','Microsoft Office BusinessPro','com.microsoft.autoupdate2'),
        @('Copilot for Xcode','com.intii.CopilotForXcode','GitHub Copilot for Xcode','com.github.CopilotForXcode')
    )) {
        $fixtures = @{ first=(New-Manifest $pair[0] $pair[1]); second=(New-Manifest $pair[2] $pair[3]) }
        $service = New-Service
        $service.apps.old = New-Entry old "Pilot-$($pair[0])" $pair[3]
        $log = Invoke-Case @{UpdateAll=$true; AppNamePrefix='Pilot-'}
        if (!$log.Contains("Skipped unresolved apps: Pilot-$($pair[0]).") -or $log -notmatch '1 app.*Pilot-') { throw $log }
        $service = New-Service
        $service.apps.old = New-Entry old $pair[0] $pair[3]
        $log = Invoke-Case @{Upload='second'; UseExistingIntuneApp=$true}
        if ($service.apps.new1.displayName -ne $pair[2] -or $service.created -ne 1) { throw $log }
        foreach ($book in $false,$true) {
            foreach ($case in 'first','second','both','renamed','reverse','duplicate') {
                $service = New-Service
                $service.apps.old = New-Entry old $pair[0] $pair[3]
                if ($case -notin 'first','renamed','duplicate') { $service.apps.other = New-Entry other $pair[2] $pair[3] }
                if ($case -eq 'second') { $service.apps.Remove('old') }
                if ($case -eq 'renamed') { $service.apps.old.displayName = 'Company edition' }
                if ($case -eq 'reverse') { $service.apps.old = New-Entry old $pair[2] $pair[1] }
                if ($case -eq 'duplicate') { $fixtures.third = New-Manifest $pair[0] test.third }
                $log = Invoke-Case @{UpdateAll=$true; UseExistingIntuneApp=$true} -Runbook:$book
                $fixtures.Remove('third')
                if ($case -in 'both','second','reverse' -and $service.apps.other.primaryBundleVersion -ne '2.0') { throw $log }
                if ($case -in 'renamed','duplicate' -and ($log -notmatch 'Ambiguous bundle ID' -or ($service.calls -match 'POST|PATCH'))) { throw $log }
                if ($case -in 'first','both' -and ($log -match 'Ambiguous bundle ID' -or
                    $log -notmatch "1 app.*\($([regex]::Escape($pair[0]))\).*-Upload")) { throw $log }
            }
        }
    }
    $fixtures = @{ reader=(New-Manifest Reader test.new) }
    $service = New-Service
    $fixtures.other = New-Manifest Reader test.old
    $log = Invoke-Case @{Upload='reader'; CopyAssignments=$true}
    if ($service.created -ne 1 -or $service.apps.new1.primaryBundleId -ne 'test.new') { throw $log }
    $fixtures.Remove('other')
    $service = New-Service
    Set-Content ./reader.json ($fixtures.reader | ConvertTo-Json)
    $log = Invoke-Case @{Upload='reader'; LocalJsonDirectory=$root; UseExistingIntuneApp=$true}
    if ($service.created -or $log -notmatch 'Reader skipped.*local bundle ID conflicts.*entries: old.*Verify the product and release channel first.*Intune portal') { throw $log }
    Write-Host 'Corrected bundle publication, migration, shared IDs and automatic skips passed.'
}
finally {
    Pop-Location
    Remove-Item -LiteralPath $root -Recurse -Force
}
