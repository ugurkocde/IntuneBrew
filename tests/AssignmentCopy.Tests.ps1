$ErrorActionPreference = 'Stop'
$failures = @()
foreach ($file in 'IntuneBrew.ps1', 'IntuneBrew_Runbook.ps1') {
    try {
        & {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile(
                (Join-Path $PSScriptRoot "../$file"), [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $n.Name -match '^((Get|Set|Remove)-IntuneAppAssignments?|Get-IntuneAppCollection|Write-Log)$'
            }, $true)) { . ([scriptblock]::Create($fn.Extent.Text)) }

            # Run the production prefetch and post-upload conditions with a fake Graph endpoint.
            $conditions = $ast.FindAll({ param($n)
                $n -is [System.Management.Automation.Language.IfStatementAst]
            }, $true)
            $check = $conditions | Where-Object {
                $_.Clauses[0].Item1.Extent.Text -like '*$copyAssignments*updatableApps.Length*'
            } | Select-Object -First 1
            $lookup = $conditions | Where-Object {
                $_.Clauses[0].Item1.Extent.Text -like '*$copyAssignments*app.IntuneAppId*' -and
                $_.Extent.Text.Contains('$fetchedAssignments[$app.IntuneAppId]')
            } | Select-Object -First 1
            $apply = $conditions | Where-Object {
                $_.Clauses[0].Item1.Extent.Text -like '*$copyAssignments*' -and
                $_.Extent.Text -match 'Set-IntuneAppAssignments? -NewAppId'
            } | Select-Object -First 1
            $summaryCondition = $conditions | Where-Object {
                $_.Clauses[0].Item1.Extent.Text -eq '$script:assignmentWarnings.Count'
            } | Select-Object -First 1
            $successCondition = $conditions | Where-Object {
                $_.Clauses[0].Item1.Extent.Text -eq '!$script:assignmentWarnings.Count'
            } | Select-Object -First 1
            if ($file -eq 'IntuneBrew.ps1' -and !$successCondition) { throw 'Success condition missing' }
            if (!$check -or !$lookup -or !$apply) { throw 'Assignment copy conditions missing' }
            $app = @{ Name = 'Sample'; IntuneAppId = 'old' }
            $updatableApps = @($app)
            $UpdateAll = $copyAssignments = $true
            $intuneAppId = 'new'
            $appDisplayName = 'Sample'
            $appType = 'macOSDmgApp'
            $set = if ($file -like '*Runbook*') { 'Set-IntuneAppAssignments' } else { 'Set-IntuneAppAssignment' }

            function Invoke-MgGraphRequest {
                param($Method, $Uri, $Body, $ContentType)
                if ($Method -eq 'GET') {
                    if ($Uri -like '*/groups/*') { return @{ displayName = 'Staff' } }
                    if ($Uri -match '/mobileApps/old/assignments/([^/]+)$') {
                        $id = $Matches[1]
                        $state.checked += @($id)
                        if ($id -eq 'a6' -and $scenario -like 'multi *') {
                            $first = $state.items[0]
                            switch ($scenario) {
                                'multi changed' { $first.target.groupId = 'changed' }
                                'multi inclusion' { $first.target.'@odata.type' = '#microsoft.graph.groupAssignmentTarget' }
                                'multi unreadable' { throw 'Read denied' }
                                'multi missing' { $state.items = @($state.items | Select-Object -Skip 1) }
                                'multi wrong ID' {
                                    $wrong = $first | ConvertTo-Json -Depth 20 | ConvertFrom-Json
                                    $wrong.id = 'unexpected'
                                    return $wrong
                                }
                            }
                        }
                        if ($scenario -eq 'multi last gone' -and $id -eq 'a7') { $state.items = @() }
                        if ($scenario -eq 'exclusion gone' -and $id -eq 'a6') { $state.items = @() }
                        if ($scenario -eq 'unreadable' -and $id -eq 'a0') { throw 'Read denied' }
                        $current = $state.items | Where-Object { $_.id -eq $id }
                        if (!$current) {
                            $exception = [Exception]::new('Not found')
                            $exception | Add-Member NoteProperty Response ([pscustomobject]@{ StatusCode = 404 })
                            throw $exception
                        }
                        return $current
                    }
                    if ($Uri -like '*/assignments') {
                        $state.read++
                        if ($state.read -eq 2) {
                            switch ($scenario) {
                                'add exclusion' { $state.items += $data[6] }
                                'add inclusion' { $state.items += $data[1] }
                                'initially empty' { $state.items = @($data[0]) }
                                'remove assignment' { $state.items = @($data[0]) }
                                'now empty' { $state.items = @() }
                            }
                        }
                        return @{ value = @($state.items | Select-Object -First 1); '@odata.nextLink' = 'https://graph.microsoft.com/beta/next' }
                    }
                    if ($Uri -ne 'https://graph.microsoft.com/beta/next' -or $badPage -or
                        ($scenario -eq 'overview fails' -and $state.read -eq 1) -or
                        ($scenario -eq 'second fails' -and $state.read -eq 2) -or
                        ($scenario -eq 'multi page failure' -and $state.read -eq 4) -or
                        ($scenario -eq 'third fails' -and $state.read -eq 3)) { throw 'Unreadable page' }
                    if ($scenario -eq 'invalid page' -and $state.read -eq 2) { return @{ value = 'invalid' } }
                    return [pscustomobject]@{ value = @($state.items | Select-Object -Skip 1) }
                }
                $calls.Add("$Method $Uri")
                if ($Method -eq 'POST') {
                    $requests.Add(($Body | ConvertFrom-Json))
                    if ($refuse) { throw 'Graph refused exclusion' }
                    # Simulate a PATCH after assign, without mutating the list already read.
                    if ($scenario -like 'edit *' -or $scenario -eq 'reordered') {
                        $state.items = @($state.items | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
                        $first = $state.items[0]
                        switch ($scenario) {
                            'edit filter' { $first.target.deviceAndAppManagementAssignmentFilterId = 'other' }
                            'edit filter mode' { $first.target.deviceAndAppManagementAssignmentFilterType = 'exclude' }
                            'edit add filter' {
                                $first.target.deviceAndAppManagementAssignmentFilterId = 'new'
                                $first.target.deviceAndAppManagementAssignmentFilterType = 'include'
                            }
                            'edit settings' { $first.settings.nested.enabled = $true }
                            'edit array' { $first.settings.nested.values = @(2,1) }
                            'edit intent' { $first.intent = 'available' }
                            'edit target' { $first.target.'@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget' }
                            'edit group' { $first.target.groupId = 'different' }
                            'edit exclusion' { $state.items[1].target.groupId = 'different' }
                            'reordered' {
                                $first | Add-Member NoteProperty source 'direct'
                                $first | Add-Member NoteProperty sourceId 'ignored'
                                $first | Add-Member NoteProperty '@odata.etag' 'changed'
                                $first.target = [ordered]@{ groupId = 'group0'; '@odata.context' = 'ignored'; '@odata.type' = $first.target.'@odata.type' }
                                $first.settings = [ordered]@{ nested = [ordered]@{ values = @(1,2); enabled = $false }
                                    '@odata.type' = $first.settings.'@odata.type'; '@odata.context' = 'ignored' }
                            }
                        }
                    }
                    if ($scenario -like 'multi *') {
                        $state.items = @($state.items | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
                    }
                    if ($scenario -eq 'gone') { $state.items = @($data[6]) }
                    if ($scenario -eq 'all gone') { $state.items = @() }
                    if ($scenario -like 'after assign*') { $state.items += $late }
                }
                elseif ($Method -eq 'DELETE') {
                    if ($failDelete -and $Uri -like '*/a0') { throw 'Delete failed' }
                    $id = $Uri.Split('/')[-1]
                    if ($scenario -eq 'multi delete failure' -and $id -eq 'a7') { throw 'Second deletion failed' }
                    if ($scenario -eq 'multi second inclusion' -and $id -eq 'a6') {
                        $state.items[1].target.'@odata.type' = '#microsoft.graph.groupAssignmentTarget'
                    }
                    if ($scenario -eq 'still listed' -and $id -eq 'a0') { return }
                    $state.items = @($state.items | Where-Object { $_.id -ne $id })
                    if ($scenario -like 'after delete*' -and $id -eq 'a0') { $state.items += $late }
                    if ($scenario -eq 'late exclusion' -and $id -eq 'a0') { $state.items += $data[7] }
                    if ($scenario -eq 'during removal' -and $id -eq 'a0') { $state.items += $data[1] }
                }
            }
            function Invoke-Copy([string]$scenario) {
                $state.read = 0
                $state.checked = @()
                $state.items = @($data)
                if ($scenario) { $state.items = @($data[0], $data[6]) }
                if ($scenario -in 'edit filter', 'edit filter mode') { $state.items = @($data[1], $data[6]) }
                if ($scenario -eq 'add exclusion') { $state.items = @($data[0]) }
                if ($scenario -like 'after *') {
                    $state.items = @($data[0], $data[1])
                    $late = if ($scenario -like '*exclusion') { $data[7] }
                            elseif ($scenario -like '*without ID') { @{ intent = 'required'; target = $data[7].target } }
                            else { $data[2] }
                }
                if ($scenario -like 'multi *') {
                    $state.items = @($data[0], $data[6], $data[7])
                    if ($scenario -eq 'multi no ID') { $state.items[1] = @{ target = $data[6].target; intent = 'required' } }
                    if ($scenario -in 'multi success', 'multi delete failure', 'multi second inclusion', 'multi page failure') {
                        $state.items += @{ id = 'a8'; intent = 'required'; target = @{
                            '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget'; groupId = 'group8' } }
                    }
                }
                if ($scenario -eq 'same app') { $intuneAppId = 'old' }
                if ($scenario -in 'initially empty', 'always empty', 'overview fails') { $state.items = @() }
                $calls.Clear()
                $requests.Clear()
                $script:assignmentWarnings = @()
                $fetchedAssignments = @{}
                if ($scenario -eq 'shared app') {
                    $second = @{ Name = 'Second'; IntuneAppId = 'old' }
                    $updatableApps = @($app, $second)
                }
                . ([scriptblock]::Create($check.Extent.Text))
                . ([scriptblock]::Create($lookup.Extent.Text))
                . ([scriptblock]::Create($apply.Extent.Text))
                if ($scenario -eq 'shared app') {
                    $app = $second
                    $appDisplayName = $app.Name
                    $intuneAppId = 'new2'
                    . ([scriptblock]::Create($lookup.Extent.Text))
                    . ([scriptblock]::Create($apply.Extent.Text))
                }
                if ($summaryCondition) { . ([scriptblock]::Create($summaryCondition.Extent.Text)) }
                if ($successCondition) { . ([scriptblock]::Create($successCondition.Extent.Text)) }
            }
            $state = @{}
            $calls = [Collections.Generic.List[string]]::new()
            $requests = [Collections.Generic.List[object]]::new()
            $data = @()
            foreach ($kind in 'group', 'allDevices', 'allLicensedUsers', 'exclusionGroup') {
                foreach ($filtered in $false, $true) {
                    $target = @{ '@odata.type' = "#microsoft.graph.${kind}AssignmentTarget"
                        deviceAndAppManagementAssignmentFilterType = 'none'
                        deviceAndAppManagementAssignmentFilterId = $null }
                    if ($kind -like '*group') { $target.groupId = "group$($data.Count)" }
                    if ($filtered) {
                        $target.deviceAndAppManagementAssignmentFilterType = if ($kind -eq 'group') { 'include' } else { 'exclude' }
                        $target.deviceAndAppManagementAssignmentFilterId = "filter$($data.Count)"
                    }
                    $data += @{ id = "a$($data.Count)"; intent = 'required'; target = $target
                        settings = @{ '@odata.type' = '#microsoft.graph.mobileAppAssignmentSettings'; nested = @{ enabled = $false } } }
                }
            }
            $data[0].target.deviceAndAppManagementAssignmentFilterId = [guid]::Empty.ToString()
            $data[0].settings.nested.values = @(1,2)
            $unsafe = @()
            foreach ($case in 'changed', 'inclusion', 'unreadable', 'missing', 'wrong ID', 'no ID',
                    'second inclusion', 'delete failure', 'page failure') {
                $output = Invoke-Copy "multi $case" *>&1 | Out-String
                $partial = $case -in 'second inclusion', 'delete failure', 'page failure'
                $expectedLeft = if ($case -eq 'missing') { 1 } else { 2 }
                $kept = if ($case -in 'missing', 'inclusion', 'second inclusion') { 1 } else { 2 }
                $deleted = if ($partial) { 1 } else { 0 }
                if ($state.items.Count -ne $expectedLeft -or $state.items[-1].id -notin 'a7', 'a8' -or
                    $calls -like 'DELETE */a8' -or ($case -ne 'delete failure' -and $calls -like 'DELETE */a7') -or
                    ($partial -and $state.read -ne 4) -or ($case -eq 'second inclusion' -and $state.checked -contains 'a7') -or
                    ($case -eq 'wrong ID' -and $output -notmatch 'Unexpected assignment ID') -or
                    ($case -eq 'page failure' -and $output -notmatch 'Unreadable page') -or
                    ($case -eq 'delete failure' -and $output -notmatch 'Second deletion failed') -or
                    $output -notmatch "$expectedLeft assignments? remains?" -or
                    $output -notmatch "Exclusions kept: $kept, deleted: $deleted" -or
                    $output -notmatch 'assignment warnings for Sample') { $unsafe += $case }
            }
            $output = Invoke-Copy 'multi last gone' *>&1 | Out-String
            if ($output -notmatch '0 assignments remain' -or $output -match 'Exclusions kept' -or
                $output -notmatch 'Exclusions deleted: 1' -or $calls -like 'DELETE */a7') { $unsafe += 'last exclusion missing' }
            $output = Invoke-Copy 'multi success' *>&1 | Out-String
            if ($state.items.Count -or $state.read -ne 5 -or ($state.checked -join ',') -ne 'a0,a6,a7,a8' -or
                $script:assignmentWarnings.Count) { $unsafe += 'normal cleanup' }
            if ($unsafe.Count) { throw "Exclusion cleanup or warning failed for $($unsafe -join ', ')" }

            # Run cleanup on its own. Only the Runbook logger may emit success-stream records.
            $remove = $set -replace '^Set-', 'Remove-'
            $state.items = @($data[0], $data[6])
            $records = @(& $remove -OldAppId old -AssignmentsToRemove $state.items 6>$null)
            if (@($records | Where-Object { $file -eq 'IntuneBrew.ps1' -or $_ -isnot [string] -or $_ -notmatch '\[Info\]' }).Count) {
                throw 'Cleanup leaked nested function output'
            }
            $missedEdits = @()
            foreach ($change in 'edit filter', 'edit filter mode', 'edit add filter', 'edit settings', 'edit array', 'edit intent',
                    'edit target', 'edit group', 'edit exclusion', 'unreadable', 'gone', 'all gone') {
                $output = Invoke-Copy $change *>&1 | Out-String
                $reason = switch ($change) {
                    'unreadable' { 'Could not verify assignment a0.*Read denied' }
                    { $_ -like '*gone' } { 'already removed' }
                    default { 'changed' }
                }
                $expectedDeletes = if ($change -eq 'edit exclusion') { 1 } else { 0 }
                if ($state.read -ne 3 -or $calls.Count -ne (1 + $expectedDeletes) -or $calls -like 'DELETE */a6' -or
                    $output -notmatch $reason -or $output -notmatch 'assignment warnings for Sample' -or
                    $output -match 'All operations completed successfully' -or
                    ($change -eq 'all gone' -and ($output -match 'Exclusions kept' -or $output -notmatch '0 assignments remain')) -or
                    ($change -eq 'edit exclusion' -and $output -notmatch '1 assignment remains') -or
                    ($change -eq 'edit settings' -and $output -notmatch '2 assignments remain')) { $missedEdits += $change }
            }
            if ($missedEdits.Count) { throw "Unsafe cleanup or missing warning for $($missedEdits -join ', ')" }
            $output = Invoke-Copy 'exclusion gone' *>&1 | Out-String
            if ($calls.Count -ne 2 -or $calls -like 'DELETE */a6' -or $output -notmatch '0 assignments remain' -or
                $output -match 'Exclusions kept' -or $output -notmatch 'already removed') { throw 'Incorrect warning after exclusion disappeared' }
            $output = Invoke-Copy 'reordered' *>&1 | Out-String
            if ($script:assignmentWarnings.Count -or $state.items.Count -or ($state.checked -join ',') -ne 'a0,a6') {
                throw "Equivalent assignments were not verified and removed. $output"
            }
            foreach ($scenarioName in 'add exclusion', 'add inclusion', 'initially empty', 'remove assignment') {
                $output = Invoke-Copy $scenarioName *>&1 | Out-String
                $copied = $requests[0].mobileAppAssignments
                $expected = switch ($scenarioName) {
                    'add exclusion' { 'group6,group0' }
                    'add inclusion' { 'group6,group0,group1' }
                    default { 'group0' }
                }
                if (($copied.target.groupId -join ',') -ne $expected -or $state.items.Count -or
                    $calls.Count -ne ($copied.Count + 1) -or $output -notmatch 'using current assignments') {
                    throw "$scenarioName used stale assignments or missed the change notice. Calls: $calls"
                }
            }
            $missedWarnings = @()
            foreach ($timing in 'after assign', 'after delete') {
                foreach ($kind in 'inclusion', 'exclusion', 'without ID') {
                    $output = Invoke-Copy "$timing $kind" *>&1 | Out-String
                    if ($state.read -ne 3 -or $state.items.Count -ne 1 -or $calls.Count -ne 3 -or
                        $output -notmatch 'not copied' -or $output -notmatch 'assignment warnings for Sample') {
                        $missedWarnings += "$kind $timing"
                    }
                }
            }
            $output = Invoke-Copy 'shared app' *>&1 | Out-String
            if ($requests.Count -ne 1 -or $state.items.Count -or $output -notmatch 'Second.*had 2 assignments' -or
                $output -notmatch 'assignment warnings for Second' -or $output -match 'All operations completed successfully') {
                $missedWarnings += 'second update sharing the old app'
            }
            $output = Invoke-Copy 'late exclusion' *>&1 | Out-String
            if ($state.items.Count -ne 1 -or $state.items[0].id -ne 'a7' -or $output -notmatch 'not copied' -or
                $output -notmatch 'assignment warnings for Sample') { $missedWarnings += 'late exclusion' }
            if ($missedWarnings.Count) { throw "Missing warnings for $($missedWarnings -join ', ')" }
            $output = Invoke-Copy 'still listed' *>&1 | Out-String
            if ($calls.Count -ne 2 -or $state.items.id -notcontains 'a6' -or
                $output -notmatch 'assignment warnings for Sample') { throw 'Still-listed inclusion did not protect exclusions' }
            $output = Invoke-Copy 'same app' *>&1 | Out-String
            if ($calls.Count -or $state.read -ne 1) { throw 'Copied assignments onto the source app' }
            foreach ($scenarioName in 'now empty', 'overview fails') {
                $output = Invoke-Copy $scenarioName *>&1 | Out-String
                if ($calls.Count -or $output -notmatch 'assignment warnings for Sample' -or $output -match 'Using current assignments' -or
                    $output -notmatch 'will not retry' -or $output -notmatch 'manually' -or
                    ($scenarioName -eq 'overview fails' -and $output -notmatch 'could not verify')) { throw "Missing warning for $scenarioName" }
            }
            if ($file -eq 'IntuneBrew.ps1') {
                $interactive = $conditions | Where-Object {
                    $_.Clauses[0].Item1.Extent.Text -eq '$updatableApps.Length -gt 0' -and
                    $_.Extent.Text.Contains('Checking Assignments for Updated Apps')
                } | Select-Object -First 1
                $interactiveCheck = {
                    param([switch]$UseExistingIntuneApp)
                    $updateExistingIntuneApp = $UseExistingIntuneApp.IsPresent
                    $scenario = 'overview fails'
                    $state.read = 0
                    $copyAssignments = $false
                    $script:assignmentWarnings = @()
                    . ([scriptblock]::Create($interactive.Extent.Text))
                    . ([scriptblock]::Create($summaryCondition.Extent.Text))
                }
                $output = & $interactiveCheck *>&1 | Out-String
                if ($output -notmatch 'assignment warnings for Sample') { throw 'Interactive overview failure missing from summary' }
                $output = & $interactiveCheck -UseExistingIntuneApp *>&1 | Out-String
                if ($output -match 'assignment warnings for Sample') { throw 'In-place update unexpectedly reported a copy warning' }
            }
            $output = Invoke-Copy 'always empty' *>&1 | Out-String
            if ($calls.Count -or $output -notmatch 'No assignments to copy' -or $script:assignmentWarnings.Count) { throw 'Expected empty current list' }
            foreach ($scenarioName in 'second fails', 'invalid page') {
                $output = Invoke-Copy $scenarioName *>&1 | Out-String
                if ($calls.Count -or $output -notmatch 'will not retry' -or $output -notmatch 'manually' -or
                    $output -notmatch 'assignment warnings for Sample' -or
                    ($scenarioName -eq 'invalid page' -and $output -notmatch 'Invalid Graph collection page')) { throw "$scenarioName did not stop copying safely" }
            }
            foreach ($scenarioName in 'during removal', 'third fails') {
                $output = Invoke-Copy $scenarioName *>&1 | Out-String
                if ($state.read -ne 3 -or $calls.Count -ne 2 -or $calls[1] -notlike 'DELETE */a0' -or
                    $state.items.id -notcontains 'a6' -or $output -notmatch 'assignment warnings for Sample' -or
                    ($scenarioName -eq 'third fails' -and $output -notmatch 'Could not verify remaining assignments.*Unreadable page') -or
                    ($scenarioName -eq 'during removal' -and $state.items.id -notcontains 'a1')) { throw "$scenarioName left exclusions unprotected" }
            }
            foreach ($shape in 'Hashtable', 'PSCustomObject') {
                if ($shape -eq 'PSCustomObject') { $data = $data | ConvertTo-Json -Depth 10 | ConvertFrom-Json }
                $output = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -ne 9 -or $calls[0] -notlike 'POST */new/assign' -or $requests.Count -ne 1) {
                    throw "$shape expected one full assign then eight deletions, got $calls"
                }
                if ($output -notmatch 'Excluded Group.*Staff') { throw 'Exclusion missing from preview' }
                $failDelete = $true
                $cleanup = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -ne 7 -or !($calls -like 'DELETE */a5') -or $calls -like 'DELETE */a[67]') {
                    throw "After failed deletion expected all six inclusions attempted and both exclusions retained, got $calls"
                }
                if ($state.read -ne 3 -or $cleanup -notmatch 'Could not remove assignment a0.*Delete failed' -or $cleanup -notmatch 'assignment warnings for Sample' -or $cleanup -notmatch 'Sample.*3 assignments remain') { throw 'Incorrect cleanup warning' }
                $failDelete = $false
                $data[0].id = $null
                $cleanup = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -ne 6 -or $cleanup -notmatch 'without an ID' -or $calls -like 'DELETE */a[67]' -or $cleanup -notmatch 'Sample.*3 assignments remain') {
                    throw 'Missing ID should retain exclusions and allow remaining inclusions to be removed'
                }
                $data[0].id = 'a0'
                $output = Invoke-Copy *>&1 | Out-String
                if ($output -notmatch 'Copied 8 assignments to Sample.*filters.*exclusions' -or
                    $output.IndexOf('Copied 8') -gt $output.IndexOf('Removing assignments') -or
                    $calls[7] -notlike 'DELETE */a[67]' -or $calls[8] -notlike 'DELETE */a[67]') {
                    throw 'Expected confirmation before cleanup and exclusions deleted last'
                }
                $sent = $requests[0].mobileAppAssignments
                if ($sent.Count -ne 8 -or $sent[1].target.'@odata.type' -notlike '*exclusionGroupAssignmentTarget') { throw 'Expected exclusions first' }
                foreach ($source in $data) {
                    $filterType = $source.target.deviceAndAppManagementAssignmentFilterType
                    if ($filterType -eq 'none') { $filterType = $null }
                    $match = @($sent | Where-Object {
                        $_.target.'@odata.type' -ceq $source.target.'@odata.type' -and
                        $_.target.groupId -eq $source.target.groupId -and
                        $_.target.deviceAndAppManagementAssignmentFilterType -eq $filterType
                    })
                    if ($match.Count -ne 1 -or $match[0].intent -ne 'required' -or
                        $false -ne $match[0].settings.nested.enabled) { throw "Lost target, intent or settings for $($source.id)" }
                    if ($source.target.deviceAndAppManagementAssignmentFilterType -ne 'none') {
                        if ($match[0].target.deviceAndAppManagementAssignmentFilterId -ne $source.target.deviceAndAppManagementAssignmentFilterId) { throw 'Lost filter ID' }
                    }
                    elseif ($match[0].target.PSObject.Properties.Name -like '*AssignmentFilter*') { throw 'Sent empty filter' }
                    if (!($calls -like "DELETE */old/assignments/$($source.id)")) { throw 'Missing delete' }
                }
                $result = & $set -NewAppId new -Assignments $data
                if ($result -isnot [bool] -or !$result) { throw 'Expected Boolean success' }
                $refuse = $true
                $output = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -ne 1 -or $output -notmatch 'assignment warnings for Sample' -or $output -match 'All operations completed successfully' -or $output -notmatch 'will not retry' -or $output -notmatch 'Graph refused exclusion') { throw 'Unsafe retry, removal or missing warning' }
                $result = & $set -NewAppId new -Assignments $data 3>$null
                if ($result -isnot [bool] -or $result) { throw 'Expected Boolean failure' }
                $refuse = $false
                $badPage = $true
                $output = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -or $output -notmatch 'Unreadable page') { throw 'Incomplete read was used or hidden' }
                $badPage = $false
            }
            $appType = 'macOSPkgApp'
            foreach ($bad in @(
                @{ '@odata.type' = '#microsoft.graph.otherallDevicesAssignmentTarget'; groupId = 'x' },
                @{ groupId = 'x' },
                @{ '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget' },
                @{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget' }
            )) {
                $data[-1].target = $bad
                $output = Invoke-Copy *>&1 | Out-String
                if ($calls.Count -or $output -notmatch 'a7') { throw 'Invalid target was used or hidden' }
            }
            $data[-1].target = @{ '@odata.type' = '#microsoft.graph.allDevicesAssignmentTarget'
                deviceAndAppManagementAssignmentFilterType = 'include' }
            $output = Invoke-Copy *>&1 | Out-String
            if ($calls.Count -or $output -notmatch 'filter') { throw 'Incomplete filter widened scope' }
            $data[-1].target = $data[0].target
            $data[-1].intent = 'uninstall'
            $output = Invoke-Copy *>&1 | Out-String
            if ($calls.Count -or $output -notmatch 'uninstall') { throw 'PKG accepted uninstall' }
            $appType = 'macOSDmgApp'
            $failDelete = $true
            $null = Invoke-Copy *>&1
            if ($requests[0].mobileAppAssignments.intent -notcontains 'uninstall' -or $calls -like 'DELETE */a6') { throw 'Lost DMG uninstall or removed exclusion after failed delete' }
            $failDelete = $false
            $data = @(@{ id = 'single'; intent = 'available'; target = @{
                '@odata.type' = '#microsoft.graph.allLicensedUsersAssignmentTarget' } })
            $output = Invoke-Copy *>&1 | Out-String
            if ($output -notmatch 'Copied 1 assignment to Sample' -or $output -match 'Copied 1 .*filters|Copied 1 .*exclusions') {
                throw 'Incorrect single assignment confirmation'
            }
            $single = $requests[0].mobileAppAssignments
            if ($single -isnot [array] -or $single.Count -ne 1 -or $single[0].PSObject.Properties['settings'] -or
                $calls.Count -ne 2) { throw 'Invalid single assignment payload' }
            Write-Host "$file assignment tests passed."
        }
    }
    catch { $failures += "$file line $($_.InvocationInfo.ScriptLineNumber) $_" }
}
if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
