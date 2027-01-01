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
    @{ old=$rows; new=@(); calls=@(); deleted=@(); pauses=@(); phase='fresh'; hits=0 }
}
function Start-Sleep { param($Seconds) $service.pauses += $Seconds }
function Invoke-MgGraphRequest {
    param($Method,$Uri,$Body)
    $route = $Uri -replace '^.*/mobileApps/',''
    if ($route -eq "old/assignments" -and $service.phase -eq "protectI") { $service.phase = "remaining" }
    if ($route -eq "new/assignments" -and $service.phase -eq "last") { $service.phase = "protectE" }
    $key = switch ($route) {
        'new/assign' { 'post' }
        'old/assignments/i' { "$Method-i" }
        'old/assignments/e' { "$Method-e" }
        'new/assignments' { if ($service.phase -eq 'fresh') { $service.phase = 'diagnostic'; 'diagnostic' } else { $service.phase } }
        'old/assignments' { $service.phase }
        'new/page' { "$($service.phase)2" }
        'old/page' { "$($service.phase)2" }
        default { throw "Unexpected request $Method $route" }
    }
    $service.calls += $key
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
    if ($hit -and $kind -eq 'listed404') {
        $errorReply = [Exception]::new('HTTP 404')
        $errorReply | Add-Member NoteProperty StatusCode 404
        throw $errorReply
    }
    if ($hit -and $kind -eq 'listedDelete') { $service.phase = 'remaining'; return }
    if ($hit -and $kind -eq '404' -and $key -in 'GET-i','GET-e') {
        $service.old = @($service.old | Where-Object id -ne $route[-1].ToString())
    }
    if ($key -eq 'diagnostic' -and $kind -eq 'report') { throw 'Diagnostic denied' }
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
        if ($kind -in 'named','report') {
            $case = @{ status=400 }
            $details = @{error=@{message="Invalid group $excluded."}} | ConvertTo-Json -Compress
        }
        if ($kind -in 'details','named','report') {
            $exception = $case.exception ?? [Exception]::new($case.errorText ?? "HTTP 400`r`nBad request.")
            if ($case.status) { $exception | Add-Member NoteProperty StatusCode $case.status }
            elseif (!$case.errorText -and !$case.exception) { $exception | Add-Member NoteProperty StatusCode 400 }
            $record = [Management.Automation.ErrorRecord]::new($exception, 'refused', 'InvalidArgument', $null)
            $record.ErrorDetails = [Management.Automation.ErrorDetails]::new($details)
            throw $record
        }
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

$includeText = "required: included group $group filter include $filter"
$excludeText = "required: excluded group $excluded"
$unnamed = "Intune named no group. Check submitted group IDs: $group, $excluded."
$unclear = "It is unclear whether Intune saved the assignments. Check the new app's list below."
$restore = 'Check whether the deleted exclusions need to be restored.'
$manual = 'If the new list is complete and you remove old assignments manually, remove all included assignments (groups, all users, all devices) before excluded groups.'
function Assert-MoveWarning($reason,$oldText,$newText,$removed,$verified) {
    $expectedText = "Sample: $reason Old version 1.0 (ID old) assignments: $oldText. New version 2.0 (ID new) assignments: $newText."
    $expectedText += " Confirmed removals from the old app: $removed. The next run will not retry this move. Check both apps in Intune and compare both lists first. Set missing assignments manually."
    if ($verified) { $expectedText += " $manual" }
    if (@($output).Count -ne 1 -or $output -cne $expectedText) { throw "$file $fault $kind x$times applied=$carried expected <$expectedText> got <$output>" }
    if ($service.calls -contains 'DELETE-e' -and 'e' -notin $service.old.id -and
        $output -match 'No exclusions were deleted|deleted no exclusions') { throw 'Denied an applied exclusion DELETE' }
    foreach ($id in $service.deleted) {
        if ($id -like 'e*' -and $output -match 'No exclusions were deleted|deleted no exclusions') { throw "Denied deletion of $id" }
        if ($id -notin ($removed -split ', ')) { throw "Missing confirmed removal $id" }
    }
}

$normal = 'fresh fresh2 post copied copied2 protectI protectI2 GET-i DELETE-i remaining remaining2 protectE protectE2 GET-e last last2 DELETE-e'.Split()
function Test-Move($fault,$kind,$times,[bool]$carried=$false) {
    $service = New-MoveState
    $script:assignmentWarnings = @()
    $overview = $service.old
    $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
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
            if ($kind -eq 'report') { $expected += 'diagnostic' }
            elseif ($index -le 2) { $expected += 'diagnostic','diagnostic2' }
            if ($index -in 5,6,7,8) { $expected += 'remaining','remaining2' }
            if ($index -eq 13) { $expected += 'protectE','protectE2' }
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
        $oldText = if (!$recovered -and $index -in 0,1,9,10,14,15,17,18) { 'unknown' }
                   elseif ($old -eq 'ie') { "$includeText, $excludeText" }
                   elseif ($old) { $excludeText } else { 'none' }
        $newText = if ($kind -eq 'late') { $excludeText }
                   elseif ($index -in 3,4,5,6,11,12 -or $kind -eq 'report') { 'unknown' }
                   elseif ($new) { "$excludeText, $includeText" } else { 'none' }
        $removed = if ($index -lt 8 -or ($index -eq 8 -and !$carried)) { 'none' }
                   elseif (($index -eq 16 -and $carried) -or $recovered) { 'i, e' } else { 'i' }
        $one = '1 assignment remains on the old app (old). Exclusions kept: 1, deleted: 0.'
        $two = '2 assignments remain on the old app (old). Exclusions kept: 1, deleted: 0.'
        $zero = '0 assignments remain on the old app (old).'
        $unknown = "Could not verify remaining assignments. $errorText"
        $stop = "Could not verify destination assignments. $errorText Cleanup stopped."
        $reason = switch ($fault) {
            { $_ -in 'fresh','fresh2' } { "Could not read current assignments. $errorText Nothing copied or removed." }
            'post' {
                $why = if ($kind -in 'named','report') {
                    "Intune refused the assignments. HTTP 400 Bad request. Invalid group $excluded. Intune named group IDs: $excluded."
                } elseif ($kind -in '400','404','422') { "Intune refused the assignments. $errorText $unnamed" }
                elseif ($kind -in '401','403','409') { "Intune refused the assignments. $errorText" }
                else { "$unclear $errorText" }
                if ($kind -eq 'report') { $why += ' Could not read new assignments. RuntimeException. Move stopped.' }
                "Old assignments kept. $why"
            }
            { $_ -in 'copied','copied2' } { "Old assignments kept. Could not verify destination assignments. $errorText" }
            { $_ -in 'protectI','protectI2' } { "$two $stop" }
            { $_ -in 'protectE','protectE2' } { "$one $stop" }
            { $_ -in 'GET-i','GET-e' } {
                $id = $fault[-1]
                if ($kind -eq 'listed404') {
                    $count = if ($id -eq 'i') { $two } else { $one }
                    "$count Intune returned 404 for assignment $id, but the old app still lists it."
                } elseif ($kind -eq '404') {
                    $count = if ($id -eq 'i') { $one } else { $zero }
                    "$count Assignment $id was already removed from the old app. The last verified new list included the copy."
                } elseif ($kind -eq 'edit') { "$two Assignment i changed after the copy and was not deleted." }
                elseif ($id -eq 'i') { "$two Could not verify assignment i. $errorText" }
                else { "$one Could not verify assignment e. $errorText" }
            }
            { $_ -in 'DELETE-i','DELETE-e' } {
                $id = $fault[-1]
                $count = if ($old -eq 'ie') { $two } elseif ($old) { $one } else { "$zero Exclusions deleted: 1." }
                if ($kind -eq 'listedDelete') {
                    "$count Intune still lists an inclusion on the old app. Exclusion cleanup stopped. Intune accepted DELETE for assignment i, but the old app still lists it. Check its current state."
                } elseif ($kind -in '400','403','429') { "$count Could not remove assignment $id. $errorText" }
                else {
                    $state = if ($carried) { 'confirmed absent' } else { 'still present' }
                    "$count DELETE response uncertain for assignment $id. $errorText Assignment ${id}: $state."
                }
            }
            { $_ -in 'remaining','remaining2' } { "$unknown This move deleted no exclusions. The current exclusion list is unknown." }
            { $_ -in 'last','last2' } {
                $cause = switch ($kind) {
                    'timeout' { 'TimeoutException' }
                    'connection' { 'HttpRequestException' }
                    default { $errorText }
                }
                if ($retry) { $unknown += " An earlier read of the old list failed: $cause. Cleanup stopped." }
                "Last confirmed counts before the failed read: $one $unknown"
            }
            { $_ -in 'uncertain','uncertain2' } {
                if ($recovered) { "$zero Exclusions deleted: 1. DELETE response uncertain for assignment e. lost DELETE Assignment e: confirmed absent." }
                else { "DELETE response uncertain for assignment e. lost DELETE $unknown Assignment e: state unknown. Exclusion cleanup stopped. Check which exclusions need to be restored." }
            }
        }
        if ($removed -eq 'i, e') { $reason += " $restore" }
        Assert-MoveWarning $reason $oldText $newText $removed ($index -ge 7 -and $index -notin 11,12)
    }
    if ($bad) { throw "$file $fault $kind x$times applied=$carried expected $expected old=$old new=$new. Got $($service.calls) old=$($service.old.id) new=$($service.new.Count) pauses=$($service.pauses). $output" }
}

# Three inclusions followed by one to three exclusions. Fail at a deletion
# boundary, or while checking the next exclusion after a confirmed DELETE.
function Test-RemovalWarnings($size,$after,$kind,$readError=$null,$cause='HTTP 503') {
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
                if ($readError) { throw $readError }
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
    $removed = if ($ids.Count) { $ids -join ', ' } else { 'none' }
    $deleted = [Math]::Max(0,$confirmed - 3)
    $left = $size - $deleted
    $count = if ($left -eq 1) { '1 assignment remains' } else { "$left assignments remain" }
    $counts = "$count on the old app (old). Exclusions kept: $left, deleted: $deleted."
    $targets = @($excludeText,'required: excluded group 55555555-5555-5555-5555-555555555555','required: excluded group 66666666-6666-6666-6666-666666666666') | Select-Object -First $size
    $oldText = 'unknown'
    $newText = "$($targets -join ', '), $includeText, available: all users, required: all devices"
    $verified = $true
    $unknown = if ($deleted) { "Exclusions deleted: $deleted. The state of the other exclusions is unknown." }
               else { 'This move deleted no exclusions. The current exclusion list is unknown.' }
    $reason = switch ($kind) {
        'offline' {
            $stop = 'Could not verify destination assignments. offline Cleanup stopped.'
            if ($position -ne 3) { $newText = 'unknown'; $verified = $false }
            if ($position -lt 3) { "$stop Could not verify remaining assignments. offline $unknown" }
            elseif ($position -eq 3) { "Could not verify remaining assignments. offline $unknown" }
            else {
                $oldText = ($targets | Select-Object -Skip $deleted) -join ', '
                "$counts $stop"
            }
        }
        'lost' {
            $why = "DELETE response uncertain for assignment $after. lost DELETE"
            if ($position -lt 3) {
                $verified = $false
                $newText = 'unknown'
                $why += ' Could not verify destination assignments. offline Cleanup stopped.'
            }
            if ($position -eq 4) { $unknown = 'Exclusion cleanup stopped. Check which exclusions need to be restored.' }
            "$why Could not verify remaining assignments. offline Assignment ${after}: state unknown. $unknown"
        }
        'repeat-inclusion' {
            $oldText = "$($targets[1]), $includeText"
            "2 assignments remain on the old app (old). Exclusions kept: 1, deleted: 1. An earlier read of the old list failed: HTTP 503. Cleanup stopped. Intune still lists an inclusion on the old app. Exclusion cleanup stopped. 1 assignment(s) were not copied."
        }
        'repeat-gone' {
            $oldText = 'none'
            "0 assignments remain on the old app (old). Exclusions deleted: 1. An earlier read of the old list failed: HTTP 503. Cleanup stopped. Assignment e2 was already removed from the old app. The new app still has the copy."
        }
        'repeat-changed' {
            $oldText = $targets[1] -replace 'required:', 'available:'
            "$counts An earlier read of the old list failed: HTTP 503. Cleanup stopped. Assignment e2 changed after the copy and was not deleted."
        }
        'listed' {
            $oldText = $targets -join ', '
            "$counts Could not verify assignment e2. Unreadable item Intune accepted DELETE for assignment e, but the old app still lists it. Check its current state."
        }
        'page' { "Last confirmed counts before the failed read: $counts Could not verify remaining assignments. Unreadable page" }
        { $_ -in 'gone','changed' } {
            $why = if ($kind -eq 'gone') { 'was already removed from the old app. The last verified new list included the copy.' }
                   else { 'changed after the copy and was not deleted.' }
            "Assignment e2 $why Could not verify remaining assignments. Exclusion check failed before retry. An earlier read of the old list failed: $cause. Cleanup stopped. $unknown"
        }
        default {
            $errorText = if ($kind -eq 'timeout') { 'timeout' } else { "HTTP $kind" }
            "Could not verify assignment e2. $errorText Could not verify remaining assignments. $errorText $unknown"
        }
    }
    if ($deleted) { $reason += " $restore" }
    Assert-MoveWarning $reason $oldText $newText $removed $verified
}

function Test-WarningText {
    $failures = @()
    $move = @{ OldVersion='1.0'; OldId='old'; NewVersion='2.0'; NewId='new' }
    $include = "required: included group $group filter include $filter"
    $exclude = "required: excluded group $excluded"
    $advice = 'Confirmed removals from the old app: none. The next run will not retry this move. Check both apps in Intune and compare both lists first. Set missing assignments manually.'
    $rows = (New-MoveState).old
    $targets = @(
        @{ name='mixed'; rows=@($rows[0],@{}); text="$include, unknown assignment" }
        @{ name='missing group'; rows=@(@{intent='required';target=@{'@odata.type'='#microsoft.graph.groupAssignmentTarget'}},$rows[1]); text="unknown assignment, $exclude" }
        @{ name='users'; rows=@(@{intent='available';target=@{'@odata.type'='#microsoft.graph.allLicensedUsersAssignmentTarget'}}); text='available: all users' }
        @{ name='devices'; rows=@(@{intent='required';target=@{'@odata.type'='#microsoft.graph.allDevicesAssignmentTarget'
            deviceAndAppManagementAssignmentFilterType='exclude';deviceAndAppManagementAssignmentFilterId=$filter}}); text="required: all devices filter exclude $filter" }
        @{ name='other'; rows=@(@{intent='required';target=@{'@odata.type'='#microsoft.graph.otherTarget'}}); text='required: #microsoft.graph.otherTarget' }
    )
    foreach ($case in $targets) {
        $message = Write-AssignmentMoveWarning $move Sample 'Read failed.' $case.rows 3>&1
        if ($message.Message -cne "Sample: Read failed. Old version 1.0 (ID old) assignments: $($case.text). New version 2.0 (ID new) assignments: unknown. $advice") {
            $failures += $case.name
        }
    }

    $headers = "POST https://example.invalid/groups/$group`r`nrequest-id: 44444444-4444-4444-4444-444444444444`r`nx-group: $group`r`n`r`n"
    $refusal = 'Intune refused the assignments. HTTP 400 Bad request.'
    $unnamed = "Intune named no group. Check submitted group IDs: $group, $excluded."
    $uncertain = "It is unclear whether Intune saved the assignments. Check the new app's list below. timeout"
    $fault = 'post'
    $times = 1
    foreach ($case in @(
        @{ name='body'; body="{`n `"error`": {`"message`":`"Invalid group\n$excluded.`",`"code`":`"private`"}`n}"; reason="$refusal Invalid group $excluded. Intune named group IDs: $excluded." }
        @{ name='nested'; body=(@{error=@{message=(@{Message="Invalid group $excluded. - Operation ID: $filter";ActivityId=$filter;ServiceAddress='https://example.invalid'} | ConvertTo-Json -Compress)}} | ConvertTo-Json -Compress); reason="$refusal Invalid group $excluded. Intune named group IDs: $excluded." }
        @{ name='no service error'; errorText='Graph refused the request.'; body='Invalid reply'; reason="$unclear Graph refused the request." }
        @{ name='no status'; errorText='Rejected.'; body='{"error":{"message":"Invalid target."}}'; reason="$unclear Rejected. Invalid target." }
        @{ name='no status server'; errorText='Failed.'; body='{"error":{"code":"InternalServerError","message":"Unavailable."}}'; reason="$unclear Failed. Unavailable." }
        foreach ($saved in $true,$false) {
            foreach ($errorType in [TimeoutException]::new('timeout'),[Net.Http.HttpRequestException]::new('connection')) {
                @{ name="$errorType saved=$saved"; exception=$errorType; saved=$saved
                   body="{`"error`":{`"message`":`"Group $excluded.`"}}"; reason="$unclear $($errorType.Message) Group $excluded. Intune named group IDs: $excluded." }
            }
        }
        foreach ($first in 503,400) {
            $second = if ($first -eq 503) { 400 } else { 503 }
            @{ name="$first then $second"; exception=[AggregateException]::new('Attempts', [Exception[]]@([Exception]::new("HTTP $first"),[Exception]::new("HTTP $second")))
               body='{"error":{"message":"Failed."}}'; reason="$unclear Attempts (HTTP $first) (HTTP $second) Failed." }
        }
        @{ name='request format'; body="{`"error`":{`"message`":`"The request ID format is wrong for group $excluded.`"}}"; reason="$refusal The request ID format is wrong for group $excluded. Intune named group IDs: $excluded." }
        @{ name='service address'; body='{"error":{"message":"No service address is set for this app."}}'; reason="$refusal No service address is set for this app. $unnamed" }
        @{ name='plain'; plain=$true; body="BadRequest: group $excluded was not found."; reason="$refusal Intune named group IDs: $excluded." }
        @{ name='422'; status=422; errorText='HTTP 422'; body='{"error":{"message":"Invalid target. - Operation ID: hidden"}}'; reason="Intune refused the assignments. HTTP 422 Invalid target. $unnamed" }
        @{ name='named 503'; status=503; errorText='HTTP 503'; body="{`"error`":{`"message`":`"Unavailable.`",`"target`":`"$excluded`"}}"; reason="$unclear HTTP 503 Unavailable. Intune named group IDs: $excluded." }
        @{ name='malformed nested'; body='{"error":{"message":"{broken"}}'; reason="$refusal $unnamed" }
        @{ name='metadata'; body='{"error":{"message":"Denied. request-id: hidden https://example.invalid"}}'; reason="$refusal Denied. request-id: hidden $unnamed" }
        @{ name='not JSON'; body='Invalid reply'; reason="$refusal $unnamed" }
        @{ name='headers only'; body='{"error":{"message":"Denied."}}'; reason="$refusal Denied. $unnamed" }
        @{ name='other field'; body="{`"error`":{`"target`":`"$excluded`"}}"; reason="$refusal Intune named group IDs: $excluded." }
        @{ name='lost and saved'; lost=$true; saved=$true; reason=$uncertain }
        @{ name='lost and absent'; lost=$true; reason=$uncertain }
    )) {
        $service = New-MoveState
        $overview = $service.old
        $kind = if ($case.lost) { 'timeout' } else { 'details' }
        $details = if ($case.plain) { $case.body } else { $headers + $case.body }
        $carried = $case.saved
        $script:assignmentWarnings = @()
        $message = . $apply 3>&1 6>$null
        $new = if ($carried) { "$exclude, $include" } else { 'none' }
        $expected = "Sample: Old assignments kept. $($case.reason) Old version 1.0 (ID old) assignments: $include, $exclude. New version 2.0 (ID new) assignments: $new. $advice"
        if ($message.Message -cne $expected -or $service.calls -join ' ' -ne 'fresh fresh2 post diagnostic diagnostic2') {
            $failures += $case.name
        }
    }
    if ($failures) { throw "$file incorrect warning text for $($failures -join ', ')" }
}

foreach ($file in 'IntuneBrew.ps1','IntuneBrew_Runbook.ps1') {
    & {
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "../$file"),[ref]$null,[ref]$null)
        foreach ($fn in $ast.FindAll({ param($n)
            $n -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $n.Name -match '^((Get|Set|Remove)-IntuneAppAssignments?|Get-AssignmentSnapshot|Assert-DestinationAssignments|Get-IntuneAppCollection|Write-Log|Test-UploadFailure|Get-AssignmentFailure|Invoke-AssignmentRead|Write-AssignmentMoveWarning)$'
        },$true)) { . ([scriptblock]::Create($fn.Extent.Text)) }
        $block = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
            $n.Extent.Text.StartsWith('if ($copyAssignments -and $app.IntuneAppId -and $app.IntuneAppId -ne') },$true)
        $apply = [scriptblock]::Create($block.Extent.Text)
        $app = @{ IntuneAppId='old'; IntuneVersion='1.0'; GitHubVersion='2.0' }
        $copyAssignments = $true
        $sharedAssignmentSources = @{}
        $intuneAppId = 'new'
        $appDisplayName = 'Sample'
        $appType = 'macOSDmgApp'
        Test-WarningText
        foreach ($size in 1..3) {
            foreach ($id in @('i','users','devices') + @('e','e2','e3')[0..($size-1)]) {
                Test-RemovalWarnings $size $id offline
                Test-RemovalWarnings $size $id lost
            }
        }
        foreach ($failure in 'timeout','401','503','gone','changed','page') { Test-RemovalWarnings 2 e $failure }
        Test-Move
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
        Test-RemovalWarnings 2 e listed
        foreach ($change in 'repeat-inclusion','repeat-gone','repeat-changed') {
            Test-RemovalWarnings 2 e $change
        }
        foreach ($prefix in "Request ID: $filter",'https://example.invalid','{') {
            Test-RemovalWarnings 2 e changed ([TimeoutException]::new($prefix)) TimeoutException
        }
        Test-Move post 409 1
        Test-Move post 401 1
        Test-Move post 500 1
        Test-Move post named 1
        Test-Move post report 1
        Test-Move GET-i edit 1
        Test-Move GET-i listed404 1
        Test-Move GET-e listed404 1
        Test-Move DELETE-i listedDelete 1
        # Losing a target while the individual GET waits must block DELETE.
        $service = New-MoveState
        $kind = 'drift'
        $overview = $service.old
        $script:assignmentWarnings = @()
        $output = @(. $apply 3>&1 6>$null | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Message
        if ($service.old.Count -ne 2 -or $service.calls -like 'DELETE*' -or $service.pauses.Count -ne 4) { throw 'Used a stale destination' }
        $reason = '2 assignments remain on the old app (old). Exclusions kept: 1, deleted: 0. Could not verify destination assignments. Destination app new returned 1 assignments, expected 2. Cleanup stopped.'
        Assert-MoveWarning $reason "$includeText, $excludeText" $excludeText none $false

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
