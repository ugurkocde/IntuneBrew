$ErrorActionPreference = 'Stop'
$timer = [Diagnostics.Stopwatch]::StartNew()
$group = '11111111-1111-1111-1111-111111111111'
$excluded = '22222222-2222-2222-2222-222222222222'
$filter = '33333333-3333-3333-3333-333333333333'
function New-MoveState {
    $rows = @(
        @{ id='i'; intent='required'; settings=@{ notifications='showAll' }
           target=@{ '@odata.type'='#microsoft.graph.groupAssignmentTarget'; groupId=$group
                     deviceAndAppManagementAssignmentFilterType='include'; deviceAndAppManagementAssignmentFilterId=$filter } }
        @{ id='e'; intent='required'; target=@{ '@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget'; groupId=$excluded } }
    )
    @{ old=$rows; new=@(); calls=@(); deleted=@(); pauses=@(); phase='fresh'; hits=0; final=@() }
}
function Start-Sleep { param($Seconds) $service.pauses += $Seconds }
function Invoke-MgGraphRequest {
    param($Method,$Uri,$Body)
    $route = $Uri -replace '^.*/mobileApps/',''
    if ($reporting) {
        $service.final += "$Method $route"
        $side = $route.Split('/')[0]
        if ($route -eq "$side/assignments") {
            return @{value=@(if ($service[$side].Count) { $service[$side][0] })
                '@odata.nextLink'="https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$side/page"}
        }
        if ($route -eq "$side/page") { return @{value=@(if ($service[$side].Count -gt 1) { $service[$side][1] })} }
        throw "Unexpected diagnostic read $route"
    }
    if ($route -eq "old/assignments" -and $service.phase -eq "protectI") { $service.phase = "remaining" }
    if ($route -eq "new/assignments" -and $service.phase -eq "last") { $service.phase = "protectE" }
    $key = switch ($route) {
        'new/assign' { 'post' }
        'old/assignments/i' { "$Method-i" }
        'old/assignments/e' { "$Method-e" }
        'new/assignments' { $service.phase }
        'old/assignments' { $service.phase }
        'new/page' { "$($service.phase)2" }
        'old/page' { "$($service.phase)2" }
        default { throw "Unexpected request $Method $route" }
    }
    $service.calls += $key
    if ($kind -eq 'false404' -and $key -eq 'GET-e') {
        if (++$service.hits -eq 1) { throw [TimeoutException]::new('timeout') }
        $missing = [Exception]::new('HTTP 404')
        $missing | Add-Member NoteProperty StatusCode 404
        throw $missing
    }
    if ($kind -eq 'acknowledged' -and $key -eq 'DELETE-i') { $service.phase = 'remaining'; return }
    if ($kind -eq 'guard') {
        if ($key -eq 'GET-i' -and ++$service.hits -eq 1) { throw [TimeoutException]::new('timeout') }
        if ($key -eq 'protectI' -and $service.hits -eq 1) {
            $service.hits++
            $denied = [Exception]::new('HTTP 403')
            $denied | Add-Member NoteProperty StatusCode 403
            throw $denied
        }
    }
    if ($kind -eq 'drift' -and $key -eq 'GET-i') {
        $service.new = @($service.new[0])
        throw [TimeoutException]::new('timeout')
    }
    $hit = $key -eq $fault -and (++$service.hits -le $times)
    if ($hit -and $kind -eq 'edit') {
        # Edit a separate object so the snapshot already returned does not change.
        $service.old = ConvertFrom-Json -AsHashtable (ConvertTo-Json $service.old -Depth 8)
        $service.old[0].settings.notifications = 'hideAll'
    }
    if ($hit -and $kind -eq '404' -and $key -in 'GET-i','GET-e') {
        $service.old = @($service.old | Where-Object id -ne $route[-1].ToString())
    }
    if ($hit -and $kind -eq 'invalid' -and $Method -eq 'GET') { return @{} }
    if ($Method -eq 'POST') {
        if (!$hit -or $carried) {
            $service.new = ($Body | ConvertFrom-Json -AsHashtable).mobileAppAssignments
            foreach ($item in $service.new) { $item.id = "new-$($item.target.groupId)" }
        }
        if (!$hit) { $service.phase = 'copied' }
    }
    if ($Method -eq 'DELETE') {
        if (!$hit -and ($key -eq 'DELETE-i' -or $fault -notlike 'uncertain*')) { $service.deleted += $route[-1].ToString() }
        if (!$hit -or $carried) { $service.old = @($service.old | Where-Object id -ne $route[-1].ToString()) }
        $service.phase = if ($key -eq 'DELETE-i') { 'remaining' } else { 'uncertain' }
        if ($key -eq 'DELETE-e' -and $fault -like 'uncertain*') { throw [TimeoutException]::new('lost DELETE') }
    }
    if ($hit -and $kind -ne 'late') {
        if ($kind -in 'timeout','edit') { throw [TimeoutException]::new('timeout') }
        if ($kind -eq 'connection') { throw [Net.Http.HttpRequestException]::new('connection') }
        if ($kind -eq 'invalid') { throw 'invalid reply' }
        $errorReply = [Exception]::new("HTTP $kind")
        $errorReply | Add-Member NoteProperty StatusCode ([int]$kind)
        throw $errorReply
    }
    if ($Method -ne 'GET') { return }
    if ($route -match 'assignments/(i|e)$') {
        if ($key -eq 'GET-e') { $service.phase = 'last' }
        return $service.old | Where-Object id -eq $Matches[1]
    }
    $side = $route.Split('/')[0]
    $rows = $service[$side]
    if ($route -like '*/assignments') {
        return @{ value=@($rows | Select-Object -First 1)
                  '@odata.nextLink'="https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/$side/page" }
    }
    if ($hit) { return @{ value=@() } }
    if ($service.phase -eq 'copied') { $service.phase = 'protectI' }
    if ($service.phase -eq 'remaining') { $service.phase = 'protectE' }
    return @{ value=@($rows | Select-Object -Skip 1) }
}

$restore = 'Check whether the deleted exclusions need to be restored.'
$stop = 'Cleanup stopped. Review both apps manually in Intune.'
$order = "If you decided to remove assignments from the old version, compare both lists first and check the README section 'Two versions of an app are assigned'. Remove included groups, all users and all devices before excluded groups, and only if the new list is complete."
function Get-ExpectedList($rows) {
    if (!$rows.Count) { return 'empty' }
    $result = foreach ($row in $rows) {
        $t = $row.target
        $target = switch ($t.'@odata.type') {
            '#microsoft.graph.groupAssignmentTarget' { "group ID $($t.groupId)" }
            '#microsoft.graph.exclusionGroupAssignmentTarget' { "excluded group ID $($t.groupId)" }
            '#microsoft.graph.allLicensedUsersAssignmentTarget' { 'all users' }
            '#microsoft.graph.allDevicesAssignmentTarget' { 'all devices' }
        }
        if ($t.groupId -eq $group) { $target += " filter include $filter" }
        "$($row.intent): $target"
    }
    $result -join ', '
}
function Assert-MoveWarning($reason) {
    if ($service.final.Count -and ($service.final -join ' ') -ne 'GET old/assignments GET old/page GET new/assignments GET new/page') {
        throw "Unexpected warning requests: $($service.final)"
    }
    $oldList = Get-ExpectedList $service.old
    $newList = Get-ExpectedList $service.new
    if ($service.offline) { $oldList = $newList = 'could not be read' }
    elseif ($fault -like 'size=*' -and $kind -ne 'listed') { $oldList = 'could not be read' }
    $details = "Sample: Lists as read now. Old version 1.0 (ID old): $oldList. New version $appBundleVersion (ID new): $newList."
    if ($fault -eq 'post' -and $kind -in '400','401','403','404','409') {
        $details += " Intune refused the assignments. The error text the script received contains none of the group IDs that were sent: $excluded, $group."
    }
    if ($oldList -ne 'empty') { $details += " $order" }
    if ($output.Count -ne 2 -or $output[0] -cne "Sample: $reason" -or $output[1] -cne $details) { throw "$file $fault $kind x$times expected Sample: $reason got $output" }
}

$normal = 'fresh fresh2 post copied copied2 protectI protectI2 GET-i DELETE-i remaining remaining2 protectE protectE2 GET-e last last2 DELETE-e'.Split()
function Test-Move($fault,$kind,$times,[bool]$carried=$false) {
    $service = New-MoveState
    if ($kind -eq 'noIntent') { $service.old[0].Remove('intent') }
    $script:assignmentWarnings = @()
    $overview = $service.old
    $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
    if ($kind -eq 'noIntent' -and $output) { throw "Unexpected warning for missing intent: $output" }
    $write = $fault -match '^post$|^DELETE'
    $retry = !$write -and $kind -in '429','503','timeout','connection','late','edit'
    $pauses = if ($retry) { [Math]::Min(3,$times) } else { 0 }
    $recovered = !$fault -or ($retry -and $times -le 3 -and $kind -ne 'edit')
    $warning = !$recovered -or $fault -like 'uncertain*'
    $old = ''
    $new = 2
    $sequence = $normal
    if ($fault -like 'uncertain*') { $sequence += 'uncertain','uncertain2' }
    if ($fault) {
        $index = [array]::IndexOf($sequence,$fault)
        $start = $index
        if ($fault -like '*2') { $start-- }
        if ($fault -eq 'GET-i') { $start -= 2 }
        if ($fault -in 'GET-e','last','last2') { $start = 11 }
        $expected = @($sequence | Select-Object -First ($index+1)) + $sequence[$start..$index] * $pauses
        if ($recovered) { $expected += @($sequence | Select-Object -Skip ($index+1)) }
        else {
            if ($index -le 8 -and !($fault -eq 'DELETE-i' -and $carried)) { $old = 'ie' }
            elseif ($index -lt 16 -or ($index -eq 16 -and !$carried)) { $old = 'e' }
            if ($index -lt 2 -or ($fault -eq 'post' -and !$carried)) { $new = 0 }
            if ($kind -eq '404' -and $fault -eq 'GET-i') { $old = 'e' }
            if ($kind -eq '404' -and $fault -eq 'GET-e') { $old = '' }
            if ($index -in 5,6,7,8) { $expected += 'remaining','remaining2' }
            if ($index -eq 16 -and $kind -notin '400','403','429') { $expected += 'uncertain','uncertain2' }
        }
    }
    else { $expected = $sequence }
    $bad = $script:assignmentWarnings.Count -ne [int]$warning -or $service.pauses.Count -ne $pauses -or
        ($service.pauses -ne 2) -or ($service.calls -join ' ') -ne ($expected -join ' ') -or
        ($service.old.id -join '') -ne $old -or $service.new.Count -ne $new -or
        ($new -and (($service.new.target.groupId -join ',') -ne "$excluded,$group" -or
            $service.new[1].target.deviceAndAppManagementAssignmentFilterId -ne $filter -or
            $service.new[1].settings.notifications -ne 'showAll'))
    if ($warning) {
        $errorText = switch ($kind) {
            'invalid' {
                if ($write) { 'invalid reply' }
                elseif ($fault -like 'GET-*') { 'Unexpected assignment ID in response.' }
                else { 'Invalid Graph collection page.' }
            }
            'late' { 'Destination app new returned 1 assignments, expected 2.' }
            'timeout' { 'timeout' }
            'connection' { 'connection' }
            default { "HTTP $kind" }
        }
        $unknown = "Could not verify remaining assignments. $errorText"
        $reason = switch ($fault) {
            { $_ -in 'fresh','fresh2' } { "Could not read current assignments. $errorText Nothing copied or removed. The next run will not retry because the new version is current. Set assignments manually in Intune." }
            { $_ -in 'post','copied','copied2' } { "Could not copy the full set of 2 assignments. $errorText Old assignments kept. The next run will not retry because the new version is current. Review both apps and set assignments manually in Intune." }
            { $_ -like 'protect*' } { "Could not verify destination assignments. $errorText $stop" }
            { $_ -like 'GET-*' } {
                $id = $fault[-1]
                if ($kind -eq '404') { "Assignment $id was already removed from the old app. The new app still has the copy." }
                elseif ($kind -eq 'edit') { 'Assignment i changed after the copy and was not deleted.' }
                else { "Could not verify assignment $id. $errorText" }
            }
            { $_ -like 'DELETE-*' } {
                $id = $fault[-1]
                if ($kind -in '400','403','429') { "Could not remove assignment $id. $errorText" }
                else {
                    $state = if ($carried) { 'confirmed absent' } else { 'still present' }
                    "DELETE response uncertain for assignment $id. $errorText Assignment ${id}: $state."
                }
            }
            { $_ -like 'remaining*' } { "$unknown Skipped the copied exclusion. No exclusions were deleted." }
            { $_ -like 'last*' } { $unknown }
            { $_ -like 'uncertain*' } {
                if ($recovered) { 'DELETE response uncertain for assignment e. lost DELETE Assignment e: confirmed absent.' }
                else { "DELETE response uncertain for assignment e. lost DELETE $unknown Assignment e: state unknown. Exclusion cleanup stopped. Check which exclusions need to be restored." }
            }
        }
        if ($index -in 9,10 -or ($index -gt 16 -and !$recovered)) { $reason = "Review the old app (old) in Intune. $reason" }
        elseif ($fault -eq 'DELETE-e' -and $kind -eq '429' -and $carried) {
            # A refusal after the service applied the deletion leaves the original counts stale.
            $reason = "1 assignment remains on the old app (old). Review both apps in Intune. $reason Exclusions kept: 1, deleted: 0."
        }
        elseif ($index -ge 5) {
            $count = if ($old -eq 'ie') { '2 assignments remain' } elseif ($old) { '1 assignment remains' } else { '0 assignments remain' }
            $reason = "$count on the old app (old). Review both apps in Intune. $reason"
            if ($old) { $reason += ' Exclusions kept: 1, deleted: 0.' }
            elseif ($index -ge 16) { $reason += " Exclusions deleted: 1. $restore" }
        }
        Assert-MoveWarning $reason
    }
    if ($bad) { throw "$file $fault $kind x$times applied=$carried expected $expected old=$old new=$new. Got $($service.calls) old=$($service.old.id) new=$($service.new.Count) pauses=$($service.pauses). $output" }
}

# Three inclusions followed by one to three exclusions. Fail at a deletion
# boundary, or while checking the next exclusion after a confirmed DELETE.
function Test-RemovalWarnings($size,$after,$kind) {
    $fault = "size=$size after=$after"
    $service = New-MoveState
    $service.old = @(
        $service.old[0]
        @{ id='users'; intent='available'; target=@{'@odata.type'='#microsoft.graph.allLicensedUsersAssignmentTarget'} }
        @{ id='devices'; intent='required'; target=@{'@odata.type'='#microsoft.graph.allDevicesAssignmentTarget'} }
        $service.old[1]
        if ($size -ge 2) { @{ id='e2'; intent='required'; target=@{'@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget'; groupId='55555555-5555-5555-5555-555555555555'} } }
        if ($size -ge 3) { @{ id='e3'; intent='required'; target=@{'@odata.type'='#microsoft.graph.exclusionGroupAssignmentTarget'; groupId='66666666-6666-6666-6666-666666666666'} } }
    )
    $overview = $service.old
    $script:assignmentWarnings = @()
    function Invoke-MgGraphRequest {
        param($Method,$Uri,$Body)
        $route = $Uri -replace '^.*/mobileApps/',''
        $id = $route.Split('/')[-1]
        if ($service.offline) { throw [TimeoutException]::new('offline') }
        if ($Method -eq 'POST') {
            $service.new = ($Body | ConvertFrom-Json -AsHashtable).mobileAppAssignments
            foreach ($item in $service.new) { $item.id = "new-$($item.target.groupId)-$($item.intent)" }
            return
        }
        if ($Method -eq 'DELETE') {
            if ($kind -eq 'listed' -and $id -eq $after) { $service.listed = $true; return }
            $service.old = @($service.old | Where-Object id -ne $id)
            if ($id -eq $after -and $kind -eq 'lost') {
                $service.offline = $true
                throw [TimeoutException]::new('lost DELETE')
            }
            $service.deleted += $id
            if ($id -eq $after -and $kind -eq 'offline') { $service.offline = $true }
            return
        }
        if ($route -eq 'new/assignments') { return @{value=$service.new} }
        if ($service.listed -and $id -eq 'e2') { throw 'Unreadable item' }
        if ($after -in $service.deleted) {
            if ($kind -in '401','503','timeout') {
                if ($kind -eq 'timeout') { throw [TimeoutException]::new('timeout') }
                $errorReply = [Exception]::new("HTTP $kind")
                $errorReply | Add-Member NoteProperty StatusCode ([int]$kind)
                throw $errorReply
            }
            if ($route -eq 'old/assignments') {
                if ($kind -like 'repeat-*' -and ++$service.hits -eq 2) {
                    switch ($kind) {
                        'repeat-inclusion' {
                            $added = $overview[0].Clone()
                            $added.id = 'added'
                            $service.old += $added
                        }
                        'repeat-gone' { $service.old = @() }
                        'repeat-changed' {
                            $service.old = @($service.old[0].Clone())
                            $service.old[0].intent = 'available'
                        }
                    }
                    return @{value=$service.old}
                }
                if ($kind -eq 'page') { throw 'Unreadable page' }
                if ($kind -eq 'gone') { $service.old = @() }
                if ($kind -eq 'changed') {
                    $service.old = @($service.old[0].Clone())
                    $service.old[0].intent = 'available'
                }
                $errorReply = [Exception]::new('HTTP 503')
                $errorReply | Add-Member NoteProperty StatusCode 503
                throw $errorReply
            }
        }
        if ($route -eq 'old/assignments') { return @{value=$service.old} }
        if (!$service.old.Count) {
            $missing = [Exception]::new('HTTP 404')
            $missing | Add-Member NoteProperty StatusCode 404
            throw $missing
        }
        return $service.old | Where-Object id -eq $id
    }
    $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
    $position = [array]::IndexOf($overview.id,$after) + 1
    $confirmed = $position - [int]($kind -in 'lost','listed')
    $ids = @($overview.id | Select-Object -First $confirmed)
    if (($service.deleted -join ',') -ne ($ids -join ',')) { throw "$fault $kind wrong removals ($ids) saw $($service.deleted) $output" }
    if ($position -eq $overview.Count -and $kind -eq 'offline') {
        # No request follows a successful final DELETE.
        if ($output -or $service.old.Count -or $script:assignmentWarnings) { throw "$fault unexpected final warning" }
        return
    }
    $deleted = [Math]::Max(0,$confirmed - 3)
    $left = $size - $deleted
    $count = if ($left -eq 1) { '1 assignment remains' } else { "$left assignments remain" }
    $status = "$count on the old app (old). Review both apps in Intune."
    $counts = "Exclusions kept: $left, deleted: $deleted."
    $unknown = if ($size -eq 1) { 'Skipped the copied exclusion. No exclusions were deleted.' }
               else { "Skipped all $size copied exclusions. No exclusions were deleted." }
    $reason = switch ($kind) {
        'offline' {
            if ($position -gt 3) { "$status Could not verify destination assignments. offline $stop $counts" }
            else {
                $why = 'Review the old app (old) in Intune.'
                if ($position -lt 3) { $why += " Could not verify destination assignments. offline $stop" }
                "$why Could not verify remaining assignments. offline $unknown"
            }
        }
        'lost' {
            $why = "Review the old app (old) in Intune. DELETE response uncertain for assignment $after. lost DELETE"
            if ($position -lt 3) { $why += " Could not verify destination assignments. offline $stop" }
            if ($position -gt 3) { $unknown = 'Exclusion cleanup stopped. Check which exclusions need to be restored.' }
            "$why Could not verify remaining assignments. offline Assignment ${after}: state unknown. $unknown"
        }
        'repeat-inclusion' {
            "2 assignments remain on the old app (old). Review both apps in Intune. Intune still lists an inclusion on the old app. Exclusion cleanup stopped. 1 assignment(s) were not copied. Set missing assignments manually in Intune. The next run will not retry because the new version is current. $counts"
        }
        'repeat-gone' {
            '0 assignments remain on the old app (old). Review both apps in Intune. Assignment e2 was already removed from the old app. The new app still has the copy. Exclusions deleted: 1.'
        }
        'repeat-changed' { "$status Assignment e2 changed after the copy and was not deleted. $counts" }
        'listed' {
            # Intune acknowledged e but kept both rows. Main counts the accepted deletion.
            if ($service.old.Count -ne 2 -or $service.new.Count -ne 5) { throw 'Unexpected list after acknowledgement' }
            "1 assignment remains on the old app (old). Review both apps in Intune. Could not verify assignment e2. Unreadable item Exclusions kept: 1, deleted: 1. $restore"
        }
        'page' { "$status Could not verify remaining assignments. Unreadable page $counts" }
        'gone' {
            # As before, the counts are out of date if another admin removes e2 while the list read fails.
            if ($service.old.Count -or $service.pauses.Count -ne 1 -or $service.new.Count -ne 5) { throw 'Unexpected concurrent removal' }
            "$status Assignment e2 was already removed from the old app. The new app still has the copy. Could not verify remaining assignments. HTTP 503 $counts"
        }
        'changed' { "$status Assignment e2 changed after the copy and was not deleted. Could not verify remaining assignments. HTTP 503 $counts" }
        default {
            $errorText = if ($kind -eq 'timeout') { 'timeout' } else { "HTTP $kind" }
            "$status Could not verify assignment e2. $errorText $counts"
        }
    }
    if ($deleted -and $kind -ne 'lost') { $reason += " $restore" }
    Assert-MoveWarning $reason
}

foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
    & {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$file"),[ref]$null,[ref]$null)
        foreach ($fn in $ast.FindAll({ param($n)
            $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -match '^((Get|Set|Remove)-IntuneAppAssignments?|Get-AssignmentSnapshot|Assert-DestinationAssignments|Get-IntuneAppCollection|Write-Log|Test-UploadFailure|Invoke-AssignmentRead|Write-AssignmentMoveDetails|Get-AssignmentFailure)$'
        },$true)) { . ([scriptblock]::Create($fn.Extent.Text)) }
        # Keep diagnostic pages separate from the fault schedule for the move.
        $diagnosticBlock = ${function:Write-AssignmentMoveDetails}
        function Write-AssignmentMoveDetails { $reporting = $true; & $diagnosticBlock @args }
        $appBundleVersion = '2.0'
        $block = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
            $n.Extent.Text.StartsWith('if ($copyAssignments -and $app.IntuneAppId -and $app.IntuneAppId -ne') },$true)
        $apply = [scriptblock]::Create($block.Extent.Text)
        $app = @{ IntuneAppId='old'; AssignmentSourceVersion='1.0'; IntuneVersion='1.0'; GitHubVersion='2.0' }
        $copyAssignments = $true
        $sharedAssignmentSources = @{}
        $intuneAppId = 'new'
        $appDisplayName = 'Sample'
        $appType = 'macOSDmgApp'
        # A reader can interrupt the second warning before the caller continues.
        & {
            $service = New-MoveState
            $overview = $service.old
            $fault = 'post'
            $kind = '403'
            $times = 1
            $script:assignmentWarnings = @()
            . $apply 3>&1 6>$null | ForEach-Object {
                if ($_ -is [Management.Automation.WarningRecord] -and $_.Message -like 'Sample: Lists as read now.*') {
                    $service.flagAtDetails = $script:assignmentWarnings -contains $appDisplayName
                }
            }
            if ($service.hits -ne 1 -or !$service.ContainsKey('flagAtDetails')) { throw "$file missing refused copy details" }
            if (!$service.flagAtDetails) { throw "$file assignment warning flag missing at second warning" }
        }

        # An empty refresh is a stop only after a nonempty or unavailable overview.
        foreach ($unavailable in $false,$true) {
            & {
                $service = New-MoveState
                $overview = if (!$unavailable) { $service.old }
                $service.old = @()
                $script:assignmentWarnings = @()
                $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
                $reason = if ($unavailable) { 'Could not verify the starting assignments because the overview was unavailable. The old app has none now.' }
                          else { 'The old app had 2 assignments at the start and has none now.' }
                Assert-MoveWarning "$reason Nothing was copied. Set assignments manually in Intune. The next run will not retry because the new version is current."
                if ($script:assignmentWarnings.Count -ne 1 -or ($service.calls -join ' ') -ne 'fresh fresh2') { throw 'Empty refresh changed the move' }
            }
        }

        # A failed page invalidates the entire list, even after a successful first page.
        foreach ($failure in 'old','new','page','written','named','escaped','encoded','underscore','hex','two','unrelated','bad-code','BadRequest','message','details','missingVersion') {
            & {
                $service = New-MoveState
                $overview = $service.old
                $script:assignmentWarnings = @()
                if ($failure -eq 'missingVersion') { $app = $app.Clone(); $app.AssignmentSourceVersion = '' }
                $message = switch ($failure) {
                    message { 'Response status code does not indicate success: 403' }
                    named { "Rejected $group" }
                    escaped { "Rejected \u0027$group\u0027" }
                    encoded { "Rejected %27$group%27" }
                    underscore { "Rejected group_$group" }
                    hex { "Rejected aa${group}bb" }
                    two { "Rejected $group and $excluded" }
                    unrelated { "Rejected $filter" }
                    default { 'Rejected' }
                }
                function Invoke-MgGraphRequest {
                    param($Method,$Uri)
                    $route = $Uri -replace '^.*/mobileApps/',''
                    $service.calls += "$Method $route"
                    if ($Method -eq 'POST') {
                        if ($failure -eq 'message') { throw $message }
                        if ($failure -in 'bad-code','BadRequest') {
                            $exception = [Exception]::new($message)
                            $exception | Add-Member NoteProperty StatusCode $failure
                            throw $exception
                        }
                        $exception = [Net.Http.HttpRequestException]::new($message,$null,400)
                        if ($failure -eq 'details') {
                            $record = [Management.Automation.ErrorRecord]::new($exception,'Rejected','InvalidOperation',$null)
                            $record.ErrorDetails = [Management.Automation.ErrorDetails]::new("Rejected $group")
                            throw $record
                        }
                        throw $exception
                    }
                    if (!$reporting) { return @{value=$service.old} }
                    if (!$service.warned) { $service.earlyRead = $true }
                    if ($route -eq 'old/page' -or $route -eq "$failure/assignments") { return @{} }
                    if ($route -eq 'old/assignments') {
                        if ($failure -eq 'written') { Write-Error 'unavailable' }
                        if ($failure -eq 'page') { return @{value=$service.old; '@odata.nextLink'='https://graph.microsoft.com/beta/deviceAppManagement/mobileApps/old/page'} }
                        return @{value=$service.old}
                    }
                    return @{value=@()}
                }
                $output = @(. $apply 3>&1 6>$null | Where-Object { $service.warned = $true; $_ -is [Management.Automation.WarningRecord] }).Message
                $oldText = if ($failure -in 'old','page','written') { 'could not be read' } else { Get-ExpectedList $service.old }
                $newText = if ($failure -eq 'new') { 'could not be read' } else { 'empty' }
                $refusal = switch ($failure) {
                    'bad-code' { '' }
                    { $_ -in 'named','escaped','encoded','underscore','hex','details' } { "Intune refused the assignments. The error text the script received contains group ID $group." }
                    two { "Intune refused the assignments. The error text the script received contains group ID $excluded and group ID $group." }
                    default { "Intune refused the assignments. The error text the script received contains none of the group IDs that were sent: $excluded, $group." }
                }
                $expected = "Sample: Could not copy the full set of 2 assignments. $message Old assignments kept. The next run will not retry because the new version is current. Review both apps and set assignments manually in Intune."
                $version = if ($failure -eq 'missingVersion') { 'unknown version' } else { '1.0' }
                $details = "Sample: Lists as read now. Old version $version (ID old): $oldText. New version 2.0 (ID new): $newText."
                if ($refusal) { $details += " $refusal" }
                $details += " $order"
                $requests = 'GET old/assignments POST new/assign GET old/assignments'
                if ($failure -eq 'page') { $requests += ' GET old/page' }
                if ($service.earlyRead -or $output.Count -ne 2 -or $output[0] -cne $expected -or $output[1] -cne $details -or $script:assignmentWarnings.Count -ne 1 -or $service.pauses.Count -or
                    ($service.calls -join ' ') -ne "$requests GET new/assignments") { throw "$file $failure $($service.calls) $output" }
            }
        }

        foreach ($size in 1..3) {
            foreach ($id in @('i','users','devices') + @('e','e2','e3')[0..($size-1)]) {
                Test-RemovalWarnings $size $id offline
                Test-RemovalWarnings $size $id lost
            }
        }
        foreach ($failure in 'timeout','401','503','gone','changed','page') { Test-RemovalWarnings 2 e $failure }
        Test-Move
        Test-Move -kind noIntent
        foreach ($request in $normal + 'uncertain','uncertain2') {
            foreach ($failure in '429','503','timeout','connection','403','404','400','invalid') {
                foreach ($duration in 1,99) {
                    Test-Move $request $failure $duration
                    if ($request -match '^post$|^DELETE' -and $failure -in '503','timeout','connection','invalid') {
                        Test-Move $request $failure $duration $true
                    }
                }
            }
        }
        foreach ($delay in 1,3,99) { Test-Move copied2 late $delay }
        foreach ($change in 'repeat-inclusion','repeat-gone','repeat-changed') {
            Test-RemovalWarnings 2 e $change
        }
        Test-Move post 408 1
        Test-Move post 409 1
        Test-Move post 401 1
        Test-Move post 500 1
        Test-Move GET-i edit 1
        Test-Move DELETE-e 429 1 $true
        Test-RemovalWarnings 2 e listed
        # A conflicting 404 on the repeat still gets the original warning, even though e remains.
        $kind = 'false404'
        $service = New-MoveState
        $overview = $service.old
        $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
        if ($service.old.Count -ne 1 -or $service.old[0].id -ne 'e' -or $service.new.Count -ne 2 -or $service.pauses.Count -ne 1 -or
            ($service.calls -join ' ') -ne (($normal[0..13] + $normal[11..13]) -join ' ')) { throw 'Unexpected 404 sequence' }
        Assert-MoveWarning '0 assignments remain on the old app (old). Review both apps in Intune. Assignment e was already removed from the old app. The new app still has the copy.'

        # An acknowledged DELETE can still be visible on the next list.
        $kind = 'acknowledged'
        $service = New-MoveState
        $overview = $service.old
        $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
        if ($service.old.Count -ne 2 -or ($service.calls -join ' ') -ne ($normal[0..10] -join ' ')) { throw 'Removed a live exclusion' }
        Assert-MoveWarning '2 assignments remain on the old app (old). Review both apps in Intune. Intune still lists an inclusion on the old app. Exclusion cleanup stopped. Exclusions kept: 1, deleted: 0.'

        # The inventory version can belong to a different entry than the assignments.
        & {
            $service = New-MoveState
            $published = @(
                @{ id='old'; primaryBundleVersion='1.0'; assignments=$service.old }
                @{ id='middle'; primaryBundleVersion='2.0'; assignments=@() }
            )
            $source = $published | Where-Object { $_.assignments.Count }
            $appBundleVersion = '3.0'
            $app = @{ AssignmentSourceVersion=$source.primaryBundleVersion; IntuneAppId=$source.id; IntuneVersion=$published[1].primaryBundleVersion; GitHubVersion='3.0' }
            $overview = $source.assignments
            $fault = 'GET-i'
            $kind = '403'
            $times = 1
            $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
            if ($service.old.Count -ne 2 -or $service.new.Count -ne 2 -or $service.deleted) { throw 'Unexpected three-version move' }
            Assert-MoveWarning '2 assignments remain on the old app (old). Review both apps in Intune. Could not verify assignment i. HTTP 403 Exclusions kept: 1, deleted: 0.'
        }

        # A failed destination check before retrying i must also stop the second inclusion.
        $service = New-MoveState
        $service.old[1].target.'@odata.type' = '#microsoft.graph.groupAssignmentTarget'
        $kind = 'guard'
        $overview = $service.old
        $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
        if ($service.old.Count -ne 2 -or $service.new.Count -ne 2 -or $service.deleted -or
            ($service.pauses -join ' ') -ne '2' -or ($service.calls -join ' ') -ne
            'fresh fresh2 post copied copied2 protectI protectI2 GET-i protectI remaining remaining2') { throw 'Continued after failed destination check' }
        Assert-MoveWarning "2 assignments remain on the old app (old). Review both apps in Intune. Could not verify destination assignments. HTTP 403 $stop"

        # Losing a target while the individual GET waits must block DELETE.
        $service = New-MoveState
        $kind = 'drift'
        $overview = $service.old
        $script:assignmentWarnings = @()
        $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
        if ($service.old.Count -ne 2 -or $service.calls -like 'DELETE*' -or $service.pauses.Count -ne 4) { throw 'Used a stale destination' }
        Assert-MoveWarning "2 assignments remain on the old app (old). Review both apps in Intune. Could not verify destination assignments. Destination app new returned 1 assignments, expected 2. $stop Exclusions kept: 1, deleted: 0."

        # The per-app budget also applies across many otherwise independent checks.
        # Use the budget initialized by the real move, before any retries.
        $kind = $fault = $null
        $service = New-MoveState
        $null = . $apply 6>$null
        $service = New-MoveState
        foreach ($n in 1..16) {
            $service.hits = 0
            try {
                Invoke-AssignmentRead $move { if (++$service.hits -eq 1) { throw [TimeoutException]::new('timeout') } }
                if ($n -eq 16) { throw 'Budget exceeded' }
            }
            catch [TimeoutException] { if ($n -ne 16) { throw } }
        }
        if ($service.pauses.Count -ne 15 -or $move.Pauses) { throw 'Wrong shared pause budget' }
        Write-Host "$file assignment read matrix passed"
    }
}
Write-Host "Assignment read matrix elapsed $($timer.Elapsed)"
